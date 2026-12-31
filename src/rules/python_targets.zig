const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const python_text = @import("python_text.zig");
const Context = @import("context.zig");
const NamePostings = @import("../linter.zig").NamePostings;
const Positions = NamePostings.Positions;
const PythonKind = scylla.python.Kind;
const PythonView = scylla.python.View;
const Range = NamePostings.Range;
const Span = scylla.Span;

altered: NamePostings,
bound: NamePostings,
folded: NamePostings,
imported: NamePostings,
modules: NamePostings,
read: NamePostings,
written: NamePostings,

const PythonTargets = @This();
pub const wildcard = "*";
const exit = "return";
const folded_length_max: u32 = 64;

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!PythonTargets {
    assert(node_count_max > 0);

    var altered: NamePostings = try .init(gpa, node_count_max);
    errdefer altered.deinit(gpa);

    var bound: NamePostings = try .init(gpa, node_count_max);
    errdefer bound.deinit(gpa);

    var folded: NamePostings = try .init(gpa, node_count_max);
    errdefer folded.deinit(gpa);

    var imported: NamePostings = try .init(gpa, node_count_max);
    errdefer imported.deinit(gpa);

    var modules: NamePostings = try .init(gpa, node_count_max);
    errdefer modules.deinit(gpa);

    var read: NamePostings = try .init(gpa, node_count_max);
    errdefer read.deinit(gpa);

    const written: NamePostings = try .init(gpa, node_count_max);

    assert(written.positions.len == bound.positions.len);

    return .{
        .altered = altered,
        .bound = bound,
        .folded = folded,
        .imported = imported,
        .modules = modules,
        .read = read,
        .written = written,
    };
}

pub fn deinit(targets: *PythonTargets, gpa: std.mem.Allocator) void {
    assert(targets.bound.positions.len == targets.written.positions.len);

    targets.written.deinit(gpa);
    targets.read.deinit(gpa);
    targets.modules.deinit(gpa);
    targets.imported.deinit(gpa);
    targets.folded.deinit(gpa);
    targets.bound.deinit(gpa);
    targets.altered.deinit(gpa);
    targets.* = undefined;
}

pub fn reset(targets: *PythonTargets) void {
    targets.altered.clear();
    targets.bound.clear();
    targets.folded.clear();
    targets.imported.clear();
    targets.modules.clear();
    targets.read.clear();
    targets.written.clear();

    assert(!targets.written.is_settled());
}

pub fn ensure(targets: *PythonTargets, context: *const Context) void {
    const count = context.front.node_count();

    assert(context.front.language == .python);
    assert(count <= targets.bound.positions.len);

    if (targets.written.is_settled()) return;

    for (0..count) |position| {
        targets.collect(context, context.view(@intCast(position)).python);
    }

    targets.altered.settle();
    targets.bound.settle();
    targets.folded.settle();
    targets.imported.settle();
    targets.modules.settle();
    targets.read.settle();
    targets.written.settle();
}

pub fn alterations(targets: *const PythonTargets, name: []const u8, range: Range) Positions {
    assert(name.len > 0);
    assert(range.first <= range.limit);

    return targets.altered.of(name, range);
}

pub fn bindings(targets: *const PythonTargets, name: []const u8, range: Range) Positions {
    assert(name.len > 0);
    assert(range.first <= range.limit);

    return targets.bound.of(name, range);
}

pub fn exits(targets: *const PythonTargets, range: Range) Positions {
    assert(range.first <= range.limit);
    assert(targets.altered.is_settled());

    return targets.altered.of(exit, range);
}

pub fn folds(targets: *const PythonTargets, name: []const u8, range: Range) Positions {
    assert(name.len > 0);
    assert(range.first <= range.limit);

    var buffer: [folded_length_max]u8 = undefined;

    return targets.folded.of(folded_of(name, &buffer), range);
}

pub fn imports(targets: *const PythonTargets, name: []const u8, range: Range) Positions {
    assert(name.len > 0);
    assert(range.first <= range.limit);

    return targets.imported.of(name, range);
}

pub fn imports_module(
    targets: *const PythonTargets,
    context: *const Context,
    module: []const u8,
) bool {
    assert(module.len > 0);
    assert(targets.modules.is_settled());

    const count = context.front.node_count();
    var positions = targets.modules.of(module, .{ .first = 0, .limit = count });

    for (0..positions.remaining()) |_| {
        const node = context.view(positions.next() orelse break).python;
        const name = module_of(context, node) orelse continue;
        if (std.mem.eql(u8, name, module)) return true;
    }

    return false;
}

pub fn reads(targets: *const PythonTargets, attribute: []const u8, range: Range) Positions {
    assert(attribute.len > 0);
    assert(range.first <= range.limit);

    return targets.read.of(attribute, range);
}

pub fn writes(targets: *const PythonTargets, name: []const u8, range: Range) Positions {
    assert(name.len > 0);
    assert(range.first <= range.limit);

    return targets.written.of(name, range);
}

pub fn name_of(context: *const Context, path: PythonView) ?[]const u8 {
    assert(path.index() < path.node_count());

    var current = path;

    for (0..path.node_count()) |_| {
        switch (current.kind()) {
            .attribute, .name_node => {
                const token = current.token_first(.identifier) orelse return null;
                const name = context.front_text(token);

                assert(name.len > 0);

                return name;
            },
            .parenthesized, .subscript => current = current.child_first() orelse return null,
            else => return null,
        }
    }

    return null;
}

fn collect(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.index() < node.node_count());
    assert(!targets.written.is_settled());

    switch (node.kind()) {
        .ann_assign, .assign, .aug_assign => targets.collect_assigned(context, node),
        .async_for, .@"for" => {
            if (node.child_first()) |target| {
                _ = targets.collect_names(context, &.{ .statement = node, .target = target });
            }
        },
        .async_with, .with => targets.collect_items(context, node),
        .@"break", .@"continue", .raise, .@"return" => targets.altered.push(exit, node.index()),
        .class_def => {
            const class = node.as_class() orelse return;
            const name = class.name_token() orelse return;

            targets.fold(context.front_text(name), node);
        },
        .delete => targets.collect_deleted(context, node),
        .except_handler => targets.collect_handled(context, node),
        .expr => targets.collect_sorted(context, node),
        .import, .import_from => targets.collect_imported(context, node),
        .named_expr => {
            const target = node.child_first() orelse return;
            const value = node.child_at(1) orelse return;
            const named = targets.collect_names(context, &.{ .statement = node, .target = target });

            if (named) targets.collect_reads(context, &.{ .statement = node, .value = value });
        },
        else => {},
    }
}

fn collect_assigned(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.index() < node.node_count());
    assert(!targets.written.is_settled());

    const assign = node.as_assign() orelse return;
    var assigned = assign.targets();
    var binds = false;

    for (0..assigned.remaining) |_| {
        const target = assigned.next() orelse break;

        if (targets.collect_names(context, &.{ .statement = node, .target = target })) binds = true;

        const name = name_of(context, target) orelse continue;

        targets.written.push(name, node.index());
    }

    if (!binds) return;
    if (node.kind() == .aug_assign) return;

    if (assign.value()) |value| {
        targets.collect_reads(context, &.{ .statement = node, .value = value });
    }
}

fn collect_deleted(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.kind() == .delete);
    assert(!targets.altered.is_settled());

    for (context.tokens_in(node.span())) |token| {
        if (token.kind == .identifier) targets.altered.push(context.text(token), node.index());
    }
}

fn collect_handled(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.kind() == .except_handler);
    assert(!targets.altered.is_settled());

    const body = node.child_first_of(.block) orelse return;
    const header: Span = .{
        .length = body.span().offset - node.span().offset,
        .offset = node.span().offset,
    };

    const tokens = context.tokens_in(header);

    for (tokens, 0..) |token, index| {
        if (index == 0) continue;
        if (token.kind != .identifier) continue;
        if (tokens[index - 1].exact_kind(PythonKind) != .as_keyword) continue;

        targets.altered.push(context.text(token), node.index());
    }
}

fn collect_imported(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.kind() == .import or node.kind() == .import_from);
    assert(!targets.imported.is_settled());

    const import = node.as_import() orelse return;
    var aliases = import.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;

        if (alias.is_wildcard()) {
            targets.imported.push(wildcard, node.index());

            continue;
        }

        const written = alias.view.token_first(.identifier) orelse continue;
        const name = context.front_text(alias.asname_token() orelse written);

        targets.imported.push(name, node.index());

        if (node.kind() == .import_from) targets.fold(name, node);
    }

    if (module_of(context, node)) |module| targets.modules.push(module, node.index());
}

fn collect_items(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.kind() == .async_with or node.kind() == .with);
    assert(!targets.bound.is_settled());

    var items = node.children_of(.with_item);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const target = item.child_at(1) orelse continue;

        _ = targets.collect_names(context, &.{ .statement = node, .target = target });
    }
}

fn collect_names(
    targets: *PythonTargets,
    context: *const Context,
    options: *const struct { statement: PythonView, target: PythonView },
) bool {
    assert(options.target.index() > options.statement.index());
    assert(!targets.bound.is_settled());

    const limit = context.node_from(options.target.span().end());
    var binds = false;
    var position = options.target.index();

    for (options.target.index()..limit) |_| {
        if (position >= limit) break;

        const node = options.target.at(position);

        switch (node.kind()) {
            .list, .parenthesized, .starred, .tuple => position += 1,
            .name_node => {
                position += 1;

                const token = node.token_first(.identifier) orelse continue;

                targets.bound.push(context.front_text(token), options.statement.index());
                binds = true;
            },
            else => {
                const next = context.node_from(node.span().end());

                assert(next > position);

                position = next;
            },
        }
    }

    return binds;
}

fn collect_reads(
    targets: *PythonTargets,
    context: *const Context,
    options: *const struct { statement: PythonView, value: PythonView },
) void {
    assert(options.value.index() > options.statement.index());
    assert(!targets.read.is_settled());

    for (options.value.index()..context.node_from(options.value.span().end())) |position| {
        const node = options.value.at(@intCast(position));
        if (node.kind() != .attribute) continue;

        const token = node.token_first(.identifier) orelse continue;

        targets.read.push(context.front_text(token), options.statement.index());
    }
}

fn collect_sorted(targets: *PythonTargets, context: *const Context, node: PythonView) void {
    assert(node.kind() == .expr);
    assert(!targets.altered.is_settled());

    const value = node.child_first() orelse return;
    const call = value.as_call() orelse return;
    const callee = call.callee() orelse return;
    if (callee.kind() != .attribute) return;

    const method = callee.token_first(.identifier) orelse return;
    if (!std.mem.eql(u8, context.front_text(method), "sort")) return;

    const receiver = callee.child_first() orelse return;
    if (receiver.kind() != .name_node) return;

    const name = receiver.token_first(.identifier) orelse return;

    targets.altered.push(context.front_text(name), node.index());
}

fn fold(targets: *PythonTargets, name: []const u8, node: PythonView) void {
    assert(name.len > 0);
    assert(!targets.folded.is_settled());

    var buffer: [folded_length_max]u8 = undefined;

    targets.folded.push(folded_of(name, &buffer), node.index());
}

fn folded_of(name: []const u8, buffer: *[folded_length_max]u8) []const u8 {
    assert(name.len > 0);

    const length = @min(name.len, folded_length_max);
    const folded = std.ascii.lowerString(buffer, name[0..length]);

    assert(folded.len == length);

    return folded;
}

fn module_of(context: *const Context, node: PythonView) ?[]const u8 {
    assert(node.index() < node.node_count());

    switch (node.kind()) {
        .import, .import_from => {},
        else => return null,
    }

    const start = node.span().offset;
    const opens_a_line = start == 0 or python_text.is_line_break(context.source[start - 1]);
    if (!opens_a_line) return null;

    const keyword = context.lexer_index_from(start);
    const position = context.significant_after(keyword) orelse return null;
    const token = context.tokens[position];
    if (token.kind != .identifier) return null;

    return context.text(token);
}
