const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const ZigView = scylla.zig.View;

const Members = struct {
    count: u32 = 0,
    names: [members_max][]const u8 = undefined,

    fn pop(members: *Members) ?[]const u8 {
        assert(members.count <= members.names.len);

        if (members.count == 0) return null;

        members.count -= 1;

        assert(members.names[members.count].len > 0);

        return members.names[members.count];
    }

    fn push(members: *Members, name: []const u8) bool {
        assert(members.count <= members.names.len);
        assert(name.len > 0);

        if (members.count == members.names.len) return false;

        members.names[members.count] = name;
        members.count += 1;

        return true;
    }
};

const Position = enum {
    continues,
    discarded,
    used,
};

const alias_chain_max: u32 = 4;
const ancestor_depth_max: u32 = 1_024;
const empty_word = "empty";
const import_word = "@import";
const init_word = "init";
const io_paths = [_][]const u8{ "Io", "std.Io" };
const members_max: u32 = 16;
const queue_paths = [_][]const u8{ "Io.Queue", "std.Io.Queue" };
const std_literal = "\"std\"";
const std_word = "std";
const this_word = "@This";
const type_scan_max: u32 = 64;
const type_word = "type";
const type_modifiers = [_][]const u8{ "&", "*", "?", "const" };
const unwrapping_marks = [_][]const u8{ "*", ".", ".*", ".?", "?" };
const value_cast = "@as";

const method_arities = std.StaticStringMap(u32).initComptime(.{
    .{ "addManyAsArray", 2 },
    .{ "addManyAsSlice", 2 },
    .{ "addManyAt", 3 },
    .{ "addOne", 1 },
    .{ "alignedAlloc", 3 },
    .{ "alignedCreate", 2 },
    .{ "allocAdvancedWithRetAddr", 4 },
    .{ "allocBytesAligned", 3 },
    .{ "allocPrint", 3 },
    .{ "allocRemaining", 2 },
    .{ "allocSentinel", 3 },
    .{ "allocWithOptions", 4 },
    .{ "allocWithOptionsRetAddr", 5 },
    .{ "append", 2 },
    .{ "appendNTimes", 3 },
    .{ "appendSlice", 2 },
    .{ "appendUnalignedSlice", 2 },
    .{ "clone", 1 },
    .{ "cloneContext", 2 },
    .{ "cloneWithAllocator", 1 },
    .{ "cloneWithAllocatorAndContext", 2 },
    .{ "cloneWithContext", 1 },
    .{ "createAdvancedWithRetAddr", 3 },
    .{ "dupe", 2 },
    .{ "dupeSentinel", 3 },
    .{ "dupeZ", 2 },
    .{ "ensureTotalCapacity", 2 },
    .{ "ensureTotalCapacityContext", 3 },
    .{ "ensureTotalCapacityPrecise", 2 },
    .{ "ensureUnusedCapacity", 2 },
    .{ "ensureUnusedCapacityContext", 3 },
    .{ "fetchPut", 3 },
    .{ "fetchPutContext", 4 },
    .{ "getOrPut", 2 },
    .{ "getOrPutAdapted", 3 },
    .{ "getOrPutContext", 3 },
    .{ "getOrPutContextAdapted", 4 },
    .{ "getOrPutValue", 3 },
    .{ "getOrPutValueContext", 4 },
    .{ "initCapacity", 2 },
    .{ "insert", 3 },
    .{ "insertSlice", 3 },
    .{ "orderedRemoveAtMany", 2 },
    .{ "orderedRemoveAtManyContext", 3 },
    .{ "pushBack", 2 },
    .{ "pushBackSlice", 2 },
    .{ "pushFront", 2 },
    .{ "pushFrontSlice", 2 },
    .{ "put", 3 },
    .{ "putContext", 4 },
    .{ "putNoClobber", 3 },
    .{ "putNoClobberContext", 4 },
    .{ "rawAlloc", 3 },
    .{ "rawRemap", 4 },
    .{ "rawResize", 4 },
    .{ "reIndex", 1 },
    .{ "reIndexContext", 2 },
    .{ "realloc", 2 },
    .{ "reallocAdvanced", 3 },
    .{ "reinit", 3 },
    .{ "remap", 2 },
    .{ "replaceRange", 4 },
    .{ "resize", 3 },
    .{ "setCapacity", 2 },
    .{ "shrinkAndFreePrecise", 2 },
    .{ "shrinkToLen", 1 },
    .{ "shrinkToLenSentinel", 1 },
    .{ "toOwnedSlice", 1 },
    .{ "toOwnedSliceSentinel", 2 },
    .{ "walk", 1 },
});

const type_builtins = [_][]const u8{
    "@Enum",
    "@EnumLiteral",
    "@FieldType",
    "@Fn",
    "@Frame",
    "@Int",
    "@Pointer",
    "@SpirvType",
    "@Struct",
    "@This",
    "@Tuple",
    "@Type",
    "@TypeOf",
    "@Union",
    "@Vector",
    "@" ++ "cImport",
    "@call",
    "@field",
    "@import",
};

pub fn arity_max(leaf: []const u8) ?u32 {
    assert(leaf.len > 0);
    assert(leaf.len <= std.math.maxInt(u32));

    return method_arities.get(leaf);
}

pub fn builtin_yields_a_type(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.front.language == .zig);

    const text = context.text(context.tokens[index]);
    if (scan.word_listed(&type_builtins, text)) return true;
    if (!std.mem.eql(u8, text, value_cast)) return false;

    const open = context.significant_after(index) orelse return false;
    const target = context.significant_after(open) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[target]), type_word);
}

pub fn stands_as_a_statement(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(context.front.language == .zig);

    var held = call.zig;

    for (0..ancestor_depth_max) |_| {
        const above = held.parent() orelse return false;

        switch (step_above(&.{ .above = above, .held = held })) {
            .continues => held = above,
            .discarded => return true,
            .used => return false,
        }
    }

    return false;
}

fn step_above(options: *const struct { above: ZigView, held: ZigView }) Position {
    assert(options.above.index() < options.held.index());
    assert(options.held.index() < options.held.tree.count());

    return switch (options.above.kind()) {
        .block, .@"defer", .@"errdefer" => .discarded,
        .@"catch", .@"orelse" => if (is_first_child(&.{
            .above = options.above,
            .held = options.held,
        })) .used else .continues,
        .@"comptime", .grouped_expression, .@"nosuspend", .@"suspend" => .continues,
        .@"for", .@"while" => step_above_loop(&.{ .above = options.above, .held = options.held }),
        .@"if" => if (is_first_child(&.{
            .above = options.above,
            .held = options.held,
        })) .used else .continues,
        .@"switch" => if (options.held.kind() == .switch_case) .continues else .used,
        .switch_case => if (is_last_child(&.{
            .above = options.above,
            .held = options.held,
        })) .continues else .used,
        else => .used,
    };
}

fn step_above_loop(options: *const struct { above: ZigView, held: ZigView }) Position {
    assert(options.above.kind() == .@"for" or options.above.kind() == .@"while");
    assert(options.above.index() < options.held.index());

    const statement = options.above.as_statement() orelse return .used;

    if (statement.else_branch()) |branch| {
        if (branch.index() == options.held.index()) return .continues;
    }

    if (statement.body()) |body| {
        if (body.index() == options.held.index()) return .discarded;
    }

    if (options.above.kind() == .@"for") return .used;
    if (is_first_child(&.{ .above = options.above, .held = options.held })) return .used;
    return .discarded;
}

fn is_first_child(options: *const struct { above: ZigView, held: ZigView }) bool {
    assert(options.above.index() < options.held.index());
    assert(options.held.index() < options.held.tree.count());

    const first = options.above.child_first() orelse return false;

    return first.index() == options.held.index();
}

fn is_last_child(options: *const struct { above: ZigView, held: ZigView }) bool {
    assert(options.above.index() < options.held.index());
    assert(options.held.index() < options.held.tree.count());

    const children = options.above.children();
    const last = children.last() orelse return false;

    return last.index() == options.held.index();
}

pub fn receives_from_an_io_queue(context: *const Context, receiver: Span) bool {
    assert(receiver.end() <= context.source.len);
    assert(context.front.language == .zig);

    const typed = path_type(context, receiver) orelse return false;

    return names_a_std_type(context, typed, &queue_paths);
}

pub fn is_an_io_handle(context: *const Context, argument: Span) bool {
    assert(argument.end() <= context.source.len);
    assert(context.front.language == .zig);

    const typed = path_type(context, argument) orelse return false;

    return names_a_std_type(context, typed, &io_paths);
}

fn names_a_std_type(context: *const Context, typed: Span, wanted: []const []const u8) bool {
    assert(typed.end() <= context.source.len);
    assert(wanted.len > 0);

    var members: Members = .{};
    var span = typed;

    for (0..alias_chain_max) |_| {
        const head = path_open(context, span, &members) orelse return false;
        const text = context.text(head);

        if (std.mem.eql(u8, text, import_word)) {
            return names_match(&.{ .head = std_word, .members = members }, wanted);
        }

        const value = alias_of(context, head) orelse {
            return names_match(&.{ .head = text, .members = members }, wanted);
        };

        span = value.span();
    }

    return false;
}

fn alias_of(context: *const Context, head: Token) ?View {
    assert(head.end() <= context.source.len);
    assert(head.length > 0);

    const bound = binding_of_token(context, head) orelse return null;
    if (bound.class != .constant) return null;

    return binding_value_of(context, bound);
}

fn names_match(
    path: *const struct { head: []const u8, members: Members },
    wanted: []const []const u8,
) bool {
    assert(path.head.len > 0);
    assert(wanted.len > 0);

    for (wanted) |expected| {
        var members = path.members;
        var parts = std.mem.splitScalar(u8, expected, '.');
        var held: ?[]const u8 = path.head;

        for (0..members_max + 2) |_| {
            const part = parts.next() orelse {
                if (held == null) return true;

                break;
            };

            if (!std.mem.eql(u8, held orelse break, part)) break;

            held = members.pop();
        }
    }

    return false;
}

fn path_type(context: *const Context, path: Span) ?Span {
    assert(path.end() <= context.source.len);
    assert(context.front.language == .zig);

    var members: Members = .{};
    var typed = head_type(context, path, &members) orelse return null;

    for (0..members_max + 1) |_| {
        const name = members.pop() orelse {
            assert(typed.end() <= context.source.len);

            return typed;
        };

        const container = container_of(context, typed) orelse return null;

        typed = field_type(context, container, name) orelse return null;
    }

    return null;
}

fn head_type(context: *const Context, path: Span, members: *Members) ?Span {
    assert(path.end() <= context.source.len);
    assert(members.count == 0);

    var span = path;

    for (0..alias_chain_max) |_| {
        const head = path_open(context, span, members) orelse return null;
        const bound = binding_of_token(context, head) orelse return null;

        if (binding_type(context, bound)) |typed| return typed;

        const value = binding_value_of(context, bound) orelse return null;
        if (value.span().offset == span.offset) return null;
        if (constructed_type(context, value.zig)) |typed| return typed;

        span = value.span();
    }

    return null;
}

fn constructed_type(context: *const Context, value: ZigView) ?Span {
    assert(value.index() < value.tree.count());

    var held = value;

    if (held.kind() == .@"try") held = held.child_first() orelse return null;
    if (held.kind() == .struct_init) return span_of_first(held);

    if (held.kind() == .call) {
        const callee = held.child_first() orelse return null;
        if (!member_starts_with(context, callee, init_word)) return null;
        return span_of_first(callee);
    }

    if (!member_starts_with(context, held, empty_word)) return null;
    return span_of_first(held);
}

fn member_starts_with(context: *const Context, view: ZigView, word: []const u8) bool {
    assert(view.index() < view.tree.count());
    assert(word.len > 0);

    if (view.kind() != .field_access) return false;

    return std.mem.startsWith(u8, context.front_text(view.token_end() - 1), word);
}

fn span_of_first(view: ZigView) ?Span {
    assert(view.index() < view.tree.count());

    const first = view.child_first() orelse return null;
    const span = first.span();

    assert(span.offset >= view.span().offset);

    return span;
}

fn path_open(context: *const Context, path: Span, members: *Members) ?Token {
    assert(path.end() <= context.source.len);
    assert(members.count <= members.names.len);

    var names: Members = .{};
    var held: ?Token = null;
    var skipped_until: u32 = 0;

    for (context.tokens_in(path)) |token| {
        if (token.offset < skipped_until) continue;
        if (!Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (held == null) {
            if (scan.word_listed(&type_modifiers, text)) continue;

            const is_import = std.mem.eql(u8, text, import_word);

            if (is_import) {
                skipped_until = std_import_end(context, token) orelse return null;
            } else {
                if (token.kind != .identifier) return null;
            }

            held = token;

            continue;
        }

        if (scan.word_listed(&unwrapping_marks, text)) continue;
        if (token.is_punctuation(.paren_open)) break;
        if (token.kind != .identifier) return null;
        if (!names.push(text)) return null;
    }

    for (0..members_max) |_| {
        const name = names.pop() orelse break;
        if (!members.push(name)) return null;
    }

    return held;
}

fn std_import_end(context: *const Context, token: Token) ?u32 {
    assert(token.end() <= context.source.len);
    assert(token.length > 0);

    const open = context.significant_from(token.end()) orelse return null;
    const literal = context.significant_after(open) orelse return null;
    const close = context.significant_after(literal) orelse return null;

    if (!std.mem.eql(u8, context.text(context.tokens[literal]), std_literal)) return null;

    return context.tokens[close].end();
}

fn container_of(context: *const Context, typed: Span) ?ZigView {
    assert(typed.end() <= context.source.len);
    assert(context.front.language == .zig);

    var span = typed;

    for (0..alias_chain_max) |_| {
        const first = type_first(context, span) orelse return null;
        const name = context.text(first);

        if (std.mem.eql(u8, name, this_word)) return container_around(context, first.offset);
        if (first.kind != .identifier) return null;
        if (first.end() != span.end()) return null;

        const value = alias_of(context, first) orelse return null;
        if (value.category() == .@"struct") return value.zig;

        span = value.span();
    }

    return null;
}

fn type_first(context: *const Context, typed: Span) ?Token {
    assert(typed.end() <= context.source.len);
    assert(context.tokens.len > 0);

    for (context.tokens_in(typed)) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (scan.word_listed(&type_modifiers, context.text(token))) continue;

        return token;
    }

    return null;
}

fn container_around(context: *const Context, offset: u32) ?ZigView {
    assert(offset < context.source.len);
    assert(context.front.language == .zig);

    const held = context.front.enclosing(.@"struct", offset) orelse context.view(0);

    assert(held.span().offset <= offset);

    return held.zig;
}

fn field_type(context: *const Context, container: ZigView, name: []const u8) ?Span {
    assert(container.index() < container.tree.count());
    assert(name.len > 0);

    var children = container.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const field = child.as_field() orelse continue;
        const token = field.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(token), name)) continue;

        const typed = field.type_of() orelse return null;

        return typed.span();
    }

    return null;
}

pub fn binding_type(context: *const Context, bound: Binding) ?Span {
    assert(bound.name.end() <= context.source.len);
    assert(context.front.language == .zig);

    if (bound.class == .parameter) return parameter_type(context, bound.name.end());
    if (bound.node >= context.front.node_count()) return null;

    const typed = context.view(bound.node).declaring_of().type_of() orelse return null;

    return typed.span();
}

fn parameter_type(context: *const Context, name_end: u32) ?Span {
    assert(name_end <= context.source.len);
    assert(context.front.language == .zig);

    const tokens = context.tokens;
    const colon = context.significant_from(name_end) orelse return null;
    if (!tokens[colon].is_punctuation(.colon)) return null;

    const first = context.significant_after(colon) orelse return null;
    const limit: u32 = @intCast(@min(tokens.len, @as(usize, first) + type_scan_max));
    var depth: u32 = 0;
    var end_index: u32 = limit;

    for (tokens[first..limit], first..) |token, position| {
        if (depth == 0) {
            if (token.is_punctuation(.comma)) {
                end_index = @intCast(position);

                break;
            }

            if (token.is_punctuation(.paren_close)) {
                end_index = @intCast(position);

                break;
            }
        }

        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
    }

    const last = significant_before_within(context, .{
        .end = end_index,
        .start = first,
    }) orelse return null;

    return .{
        .length = tokens[last].end() - tokens[first].offset,
        .offset = tokens[first].offset,
    };
}

pub fn names_outside_parentheses(context: *const Context, span: Span, word: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(word.len > 0);

    var depth: u32 = 0;

    for (context.tokens_in(span)) |token| {
        if (token.is_punctuation(.paren_open)) depth += 1;
        if (token.is_punctuation(.paren_close)) depth -|= 1;
        if (depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), word)) return true;
    }

    return false;
}

fn binding_of_token(context: *const Context, token: Token) ?Binding {
    assert(token.end() <= context.source.len);
    assert(token.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn binding_value_of(context: *const Context, bound: Binding) ?View {
    assert(bound.name.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (bound.node >= context.front.node_count()) return null;

    const declaration = context.view(bound.node).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn significant_before_within(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var cursor = options.end;

    for (0..options.end - options.start) |_| {
        cursor -= 1;

        if (Token.is_significant(context.tokens[cursor].kind)) {
            assert(cursor >= options.start);
            assert(cursor < options.end);

            return cursor;
        }
    }

    return null;
}
