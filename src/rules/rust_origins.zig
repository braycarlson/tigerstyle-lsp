const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const RustResolver = @import("rust_resolver.zig");
const RustView = scylla.rust.View;
const scan = scylla.scan;

pub const Foreign = struct {
    node: RustView,
    path: RustResolver.Path,

    pub fn pointee(foreign: *const Foreign) ?RustView {
        assert(foreign.path.count > 0);

        if (!scan.word_in(&pointer_names, foreign.path.last())) return null;
        return argument_at(foreign.node, 0);
    }
};

pub const Member = union(enum) {
    index: u32,
    name: []const u8,
    result: []const u8,
    success,
};

pub const Members = struct {
    count: u32 = 0,
    held: [members_max]Member = undefined,

    pub fn last(members: *const Members) ?Member {
        assert(members.count <= members_max);

        if (members.count == 0) return null;
        return members.held[members.count - 1];
    }

    pub fn pop(members: *Members) void {
        assert(members.count > 0);
        assert(members.count <= members_max);

        members.count -= 1;
    }

    fn push(members: *Members, member: *const Member) bool {
        assert(members.count <= members_max);

        if (members.count == members_max) return false;

        members.held[members.count] = member.*;
        members.count += 1;

        return true;
    }
};

pub const Origin = struct {
    is_exact: bool = true,
    members: Members = .{},
    node: RustView,
    owner: ?RustView = null,

    pub fn is_type(origin: *const Origin) bool {
        assert(origin.members.count <= members_max);

        return origin.node.kind().category() == .type;
    }

    pub fn type_exact(origin: *const Origin, resolver: *const RustResolver) ?RustView {
        assert(resolver.is_ready);

        if (!origin.is_exact) return null;
        if (!origin.is_type()) return null;
        if (origin.members.count > 0) return null;

        const declared = switch (typed_by(resolver, origin.node)) {
            .foreign, .other, .record => return origin.node,
            .parameter => |parameter| parameter,
        };

        const owner = origin.owner orelse return null;
        return argument_for(.{ .declared = declared, .owner = owner });
    }

    fn enter(origin: *Origin, member: *const Member) Progress {
        const child = origin.node.child_first() orelse return .unknown;

        assert(child.index() > origin.node.index());

        if (!origin.members.push(member)) return .unknown;

        origin.node = child;

        return .advanced;
    }

    fn move(origin: *Origin, node: ?RustView) Progress {
        origin.node = node orelse return .unknown;
        origin.owner = null;

        assert(origin.node.kind().is_node());

        return .advanced;
    }

    fn take(origin: *Origin, node: ?RustView) Progress {
        const found = node orelse return .settled;

        assert(origin.members.count > 0);

        origin.members.pop();
        origin.node = found;

        const is_read = origin.is_type() or origin.members.count > 0;
        if (!is_read) origin.is_exact = false;

        return .advanced;
    }

    fn unlock(origin: *Origin, node: ?RustView) Progress {
        const found = node orelse return .settled;

        assert(origin.unlocks());

        origin.members.pop();
        origin.node = found;

        if (origin.members.last()) |member| {
            if (member == .success) origin.members.pop();
        }

        return .advanced;
    }

    fn unlocks(origin: *const Origin) bool {
        const member = origin.members.last() orelse return false;

        assert(origin.members.count > 0);

        if (member != .result) return false;
        return scan.word_in(&cell_methods, member.result);
    }
};

pub const Record = struct {
    fields: RustView,
    node: RustView,
};

pub const Typed = union(enum) {
    foreign: Foreign,
    other: RustView,
    parameter: RustView,
    record: Record,

    pub fn node(typed: *const Typed) RustView {
        const held = switch (typed.*) {
            .foreign => |foreign| foreign.node,
            .other, .parameter => |other| other,
            .record => |record| record.node,
        };

        assert(held.kind().is_node());

        return held;
    }
};

const Followed = union(enum) { alias: RustView, typed: Typed };
const Method = struct { held: []const u8, name: []const u8 };
const Pair = struct { child: RustView, parent: RustView };
const Parameter = struct { declared: RustView, owner: RustView };
const Progress = enum { advanced, settled, unknown };
const members_max: u32 = 8;
const pattern_levels_max: u32 = 16;
const steps_max: u32 = 32;
const types_followed_max: u32 = 8;
const cell_methods = [_][]const u8{ "borrow", "borrow_mut", "get_mut", "lock", "read", "write" };
const cell_names = [_][]const u8{ "Mutex", "RefCell", "RwLock" };
const constructor_name = "new";
const pointer_names = [_][]const u8{
    "Arc",
    "Box",
    "ManuallyDrop",
    "MutexGuard",
    "Pin",
    "Rc",
    "Ref",
    "RefMut",
    "RwLockReadGuard",
    "RwLockWriteGuard",
};
const same_type_methods = [_][]const u8{
    "as_deref",
    "as_deref_mut",
    "as_mut",
    "as_ref",
    "by_ref",
    "clone",
    "ok",
    "take",
};
const self_name = "self";
const self_type_name = "Self";
const success_methods = [_][]const u8{
    "expect",
    "unwrap",
    "unwrap_or",
    "unwrap_or_default",
    "unwrap_or_else",
};
const success_names = [_][]const u8{ "Option", "Result" };
const success_variants = [_][]const u8{ "Ok", "Some" };

pub fn adapts(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&cell_methods, name)) return true;
    return scan.word_in(&same_type_methods, name);
}

pub fn aliased_by(resolver: *const RustResolver, annotation: RustView) ?RustView {
    assert(resolver.is_ready);
    assert(annotation.kind() == .type_path);

    return switch (typed_by_path(resolver, annotation)) {
        .alias => |aliased| aliased,
        .typed => null,
    };
}

pub fn argument_at(annotation: RustView, ordinal: u32) ?RustView {
    assert(annotation.kind().category() == .type);

    const path = annotation.child_first_of(.path) orelse return null;
    const segment = path.children_of(.path_segment).last() orelse return null;
    var children = segment.children();
    var position: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .ident, .lifetime => continue,
            else => {},
        }

        if (position == ordinal) return if (child.kind().category() == .type) child else null;

        position += 1;
    }

    return null;
}

pub fn name_of_type(resolver: *const RustResolver, typed: *const Typed) ?[]const u8 {
    assert(resolver.is_ready);

    switch (typed.*) {
        .foreign => |foreign| return foreign.path.last(),
        .other => |other| {
            if (other.kind() != .type_path) return null;

            const path = resolver.path_named(other) orelse return null;
            return path.last();
        },
        .parameter => return null,
        .record => |record| {
            const holder = record.fields.parent() orelse return null;
            const name = holder.child_first_of(.ident) orelse return null;
            return name.text(resolver.context.source);
        },
    }
}

pub fn origin_of(resolver: *const RustResolver, expression: RustView) ?Origin {
    assert(resolver.is_ready);
    assert(expression.kind().is_node());

    var origin: Origin = .{ .node = expression };

    for (0..steps_max) |_| {
        const progress = if (origin.is_type())
            advance_type(resolver, &origin)
        else
            advance(resolver, &origin);

        switch (progress) {
            .advanced => {},
            .settled => return origin,
            .unknown => return null,
        }
    }

    return null;
}

pub fn type_of(resolver: *const RustResolver, origin: *const Origin) Typed {
    assert(resolver.is_ready);
    assert(origin.is_type());

    var node = origin.node;
    var owner = origin.owner;

    for (0..types_followed_max) |_| {
        const typed = typed_by(resolver, node);

        switch (typed) {
            .foreign => |foreign| node = foreign.pointee() orelse return typed,
            .other, .record => return typed,
            .parameter => |parameter| {
                const named = owner orelse return typed;

                node = argument_for(.{ .declared = parameter, .owner = named }) orelse {
                    return typed;
                };

                owner = null;
            },
        }
    }

    return .{ .other = node };
}

pub fn typed_by(resolver: *const RustResolver, annotation: RustView) Typed {
    assert(resolver.is_ready);
    assert(annotation.kind().category() == .type);

    var current = annotation;

    for (0..types_followed_max) |_| {
        switch (current.kind()) {
            .type_group, .type_paren, .type_reference => {
                current = current.children().last() orelse break;
            },
            .type_path => switch (typed_by_path(resolver, current)) {
                .alias => |aliased| current = aliased,
                .typed => |typed| return typed,
            },
            else => break,
        }
    }

    return .{ .other = current };
}

pub fn unwraps(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    return scan.word_in(&success_methods, name);
}

fn advance(resolver: *const RustResolver, origin: *Origin) Progress {
    const node = origin.node;

    assert(node.kind().is_node());
    assert(!origin.is_type());

    return switch (node.kind()) {
        .expr_await, .expr_group, .expr_paren, .expr_reference => {
            return origin.move(node.children().last());
        },
        .expr_call => advance_call(resolver, origin),
        .expr_cast => origin.move(RustResolver.child_typed(node)),
        .expr_field => {
            return origin.enter(&(member_spelled(resolver, node) orelse return .unknown));
        },
        .expr_method_call => advance_method(resolver, origin),
        .expr_path => advance_name(resolver, origin),
        .expr_struct => advance_literal(resolver, origin),
        .expr_try => origin.enter(&.success),
        .expr_tuple => advance_tuple(origin),
        .expr_unary => dereferenced: {
            const text = node.text(resolver.context.source);
            if (!std.mem.startsWith(u8, text, "*")) break :dereferenced .settled;

            break :dereferenced origin.move(node.child_first());
        },
        else => .settled,
    };
}

fn advance_call(resolver: *const RustResolver, origin: *Origin) Progress {
    assert(origin.node.kind() == .expr_call);

    const callee = origin.node.child_first() orelse return .unknown;
    if (callee.kind() != .expr_path) return .settled;

    var path = resolver.path_named(callee) orelse return .settled;

    path.space = .value;

    if (std.mem.eql(u8, path.first(), self_type_name)) {
        const owner = resolver.implementor_at(callee.span().offset) orelse return .settled;
        const held = name_of_type(resolver, &typed_by(resolver, owner)) orelse return .settled;
        const result = result_named(resolver, &.{ .held = held, .name = path.last() });
        return origin.move(result orelse return .settled);
    }

    const result = switch (resolver.resolve(&path)) {
        .declared, .items, .module => return .settled,
        .foreign => |foreign| return advance_wrapper(origin, &foreign),
        .member => |member| result_named(
            resolver,
            &.{ .held = resolver.name_of(member.binding), .name = member.name },
        ),
        .value => |binding| result: {
            const holder = resolver.holder_of(binding) orelse return .settled;
            if (holder.kind() != .signature) return .settled;

            break :result RustResolver.child_typed(holder);
        },
    };

    return origin.move(result orelse return .settled);
}

fn advance_foreign(
    resolver: *const RustResolver,
    origin: *Origin,
    foreign: *const Foreign,
) ?Progress {
    assert(origin.is_type());
    assert(foreign.path.count > 0);

    const member = origin.members.last() orelse return .settled;
    const name = foreign.path.last();
    const argument = argument_at(foreign.node, 0);

    if (scan.word_in(&success_names, name)) {
        return if (member == .success) origin.take(argument) else .settled;
    }

    if (scan.word_in(&cell_names, name)) {
        return if (origin.unlocks()) origin.unlock(argument) else .settled;
    }

    if (member == .result) {
        if (result_named(resolver, &.{ .held = name, .name = member.result })) |result| {
            origin.owner = null;

            return origin.take(result);
        }
    }

    if (scan.word_in(&pointer_names, name)) return null;
    return .settled;
}

fn advance_literal(resolver: *const RustResolver, origin: *Origin) Progress {
    assert(origin.node.kind() == .expr_struct);

    const member = origin.members.last() orelse return .settled;

    if (member == .result) {
        const path = resolver.path_named(origin.node) orelse return .settled;
        const method: Method = .{ .held = path.last(), .name = member.result };
        return origin.take(result_named(resolver, &method));
    }

    var values = origin.node.children_of(.field_value);

    for (0..values.remaining) |_| {
        const value = values.next() orelse break;
        const held = value.children().last() orelse break;
        const spelled = member_spelled(resolver, value) orelse shorthand_of(resolver, held);

        if (same_member(.{ .member = &(spelled orelse continue), .other = &member })) {
            return origin.take(held);
        }
    }

    return .settled;
}

fn advance_method(resolver: *const RustResolver, origin: *Origin) Progress {
    assert(origin.node.kind() == .expr_method_call);

    const named = origin.node.child_first_of(.ident) orelse return .unknown;
    const name = named.text(resolver.context.source);

    if (scan.word_in(&success_methods, name)) return origin.enter(&.success);

    if (scan.word_in(&same_type_methods, name)) {
        if (origin.node.children().count() == 2) return origin.move(origin.node.child_first());
    }

    return origin.enter(&.{ .result = name });
}

fn advance_name(resolver: *const RustResolver, origin: *Origin) Progress {
    assert(origin.node.kind() == .expr_path);

    var path = resolver.path_named(origin.node) orelse return .settled;

    if (path.count == 1) {
        if (std.mem.eql(u8, path.last(), self_name)) {
            return origin.move(resolver.implementor_at(origin.node.span().offset));
        }

        const bindings = resolver.context.front.bindings();
        const name = resolver.context.tokens[path.start].span();
        const reference = bindings.reference_bound_named(name) orelse return .unknown;

        return switch (bindings.reference_at(reference).resolution) {
            .bound => |binding| advance_pattern(resolver, origin, binding),
            else => .unknown,
        };
    }

    path.space = .value;

    return switch (resolver.resolve(&path)) {
        .declared, .foreign, .items, .member, .module => .settled,
        .value => |binding| advance_pattern(resolver, origin, binding),
    };
}

fn advance_other(resolver: *const RustResolver, origin: *Origin, other: RustView) Progress {
    assert(other.kind().category() == .type);

    const member = origin.members.last() orelse return .settled;

    switch (member) {
        .index => |index| {
            if (other.kind() != .type_tuple) return .settled;
            return origin.take(other.child_at(index));
        },
        .name, .success => return .settled,
        .result => |name| {
            const held = name_of_type(resolver, &.{ .other = other }) orelse return .settled;

            origin.owner = null;

            return origin.take(result_named(resolver, &.{ .held = held, .name = name }));
        },
    }
}

fn advance_pattern(resolver: *const RustResolver, origin: *Origin, binding: u32) Progress {
    assert(binding < resolver.context.front.bindings().count());

    var current = resolver.context.view(resolver.node_of(binding)).rust;

    assert(current.kind().is_node());

    for (0..pattern_levels_max) |_| {
        const parent = current.parent() orelse return .unknown;

        switch (parent.kind()) {
            .arm => {
                const matched = parent.parent() orelse return .unknown;

                return origin.move(matched.child_first());
            },
            .expr_let, .local => return origin.move(resolver.sibling_after(current)),
            .field_pat, .pat_tuple, .pat_tuple_struct => {
                const pair: Pair = .{ .child = current, .parent = parent };
                const member = member_matched(resolver, pair) orelse return .unknown;

                if (field_matched(resolver, parent, &member)) |field| return origin.move(field);
                if (!origin.members.push(&member)) return .unknown;
            },
            .item_const, .item_static, .pat_type => {
                return origin.move(RustResolver.child_typed(parent));
            },
            .pat_ident, .pat_paren, .pat_reference, .pat_struct => {},
            else => return .unknown,
        }

        current = parent;
    }

    return .unknown;
}

fn advance_record(resolver: *const RustResolver, origin: *Origin, record: *const Record) Progress {
    assert(record.fields.kind().is_node());
    assert(record.node.kind().category() == .type);

    const member = origin.members.last() orelse return .settled;

    switch (member) {
        .index, .name => {
            const field = field_typed(resolver, record.fields, &member) orelse return .settled;

            origin.owner = record.node;

            return origin.take(field);
        },
        .result => |name| {
            const held = name_of_type(resolver, &.{ .record = record.* }) orelse return .settled;

            origin.owner = null;

            return origin.take(result_named(resolver, &.{ .held = held, .name = name }));
        },
        .success => return .settled,
    }
}

fn advance_tuple(origin: *Origin) Progress {
    assert(origin.node.kind() == .expr_tuple);

    const member = origin.members.last() orelse return .settled;
    if (member != .index) return .settled;
    return origin.take(origin.node.child_at(member.index));
}

fn advance_type(resolver: *const RustResolver, origin: *Origin) Progress {
    assert(resolver.is_ready);
    assert(origin.is_type());

    if (origin.members.count == 0) return .settled;

    for (0..types_followed_max) |_| {
        const node = switch (typed_by(resolver, origin.node)) {
            .foreign => |foreign| pointee: {
                if (advance_foreign(resolver, origin, &foreign)) |progress| return progress;

                break :pointee argument_at(foreign.node, 0);
            },
            .other => |other| return advance_other(resolver, origin, other),
            .parameter => |parameter| argument: {
                const owner = origin.owner orelse return .settled;

                origin.owner = null;

                break :argument argument_for(.{ .declared = parameter, .owner = owner });
            },
            .record => |record| return advance_record(resolver, origin, &record),
        };

        origin.node = node orelse return .settled;
    }

    return .settled;
}

fn advance_wrapper(origin: *Origin, foreign: *const RustResolver.Path) Progress {
    assert(origin.node.kind() == .expr_call);
    assert(foreign.count > 0);

    const wrapped = origin.node.child_at(1) orelse return .settled;
    const name = foreign.last();

    if (scan.word_in(&success_variants, name)) {
        const member = origin.members.last();
        const held = member orelse return .settled;
        return if (held == .success) origin.take(wrapped) else .settled;
    }

    if (!std.mem.eql(u8, name, constructor_name)) return .settled;

    const wrapper = foreign.qualifier() orelse return .settled;
    if (scan.word_in(&pointer_names, wrapper)) return origin.move(wrapped);
    if (!scan.word_in(&cell_names, wrapper)) return .settled;
    return if (origin.unlocks()) origin.unlock(wrapped) else .settled;
}

fn argument_for(parameter: Parameter) ?RustView {
    assert(parameter.declared.kind() == .type_param);
    assert(parameter.owner.kind().category() == .type);

    const generics = parameter.declared.parent() orelse return null;
    const holder = generics.parent() orelse return null;
    if (holder.kind() != .item_struct) return null;

    var children = generics.children();
    var ordinal: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.index() == parameter.declared.index()) break;
        if (child.kind() != .lifetime_param) ordinal += 1;
    }

    return argument_at(parameter.owner, ordinal);
}

fn associated_type_at(resolver: *const RustResolver, offset: u32, name: []const u8) ?RustView {
    assert(offset <= resolver.context.source.len);
    assert(name.len > 0);

    const associated = resolver.member_of_self_at(offset, &.{ .space = .type, .text = name });
    const holder = resolver.holder_of(associated orelse return null) orelse return null;
    if (holder.kind() != .impl_item_type) return null;
    return RustResolver.child_typed(holder);
}

fn enum_named(resolver: *const RustResolver, path: *const RustResolver.Path) ?RustView {
    assert(resolver.is_ready);
    assert(path.count > 1);

    const binding = if (std.mem.eql(u8, path.first(), self_type_name)) binding: {
        const offset = resolver.context.tokens[path.start].offset;
        const owner = resolver.implementor_at(offset) orelse return null;
        const named = resolver.path_named(owner) orelse return null;

        break :binding switch (resolver.resolve(&named)) {
            .declared => |declared| declared,
            else => return null,
        };
    } else switch (resolver.resolve(path)) {
        .member => |member| member.binding,
        else => return null,
    };

    const holder = resolver.holder_of(binding) orelse return null;
    if (holder.kind() != .item_enum) return null;
    return holder;
}

fn field_matched(
    resolver: *const RustResolver,
    matched: RustView,
    member: *const Member,
) ?RustView {
    assert(resolver.is_ready);
    assert(matched.kind().is_node());

    const pattern = switch (matched.kind()) {
        .field_pat => matched.parent() orelse return null,
        .pat_tuple_struct => matched,
        else => return null,
    };

    const path = resolver.path_named(pattern) orelse return null;
    const fields = fields_named(resolver, &path) orelse return null;
    return field_typed(resolver, fields, member);
}

fn field_typed(resolver: *const RustResolver, fields: RustView, member: *const Member) ?RustView {
    assert(fields.kind().is_node());

    var held = fields.children_of(.field);

    for (0..held.remaining) |position| {
        const view = held.next() orelse return null;

        const spelled: Member = if (view.child_first_of(.ident)) |name|
            .{ .name = name.text(resolver.context.source) }
        else
            .{ .index = @intCast(position) };

        if (same_member(.{ .member = &spelled, .other = member })) {
            return RustResolver.child_typed(view);
        }
    }

    return null;
}

fn fields_named(resolver: *const RustResolver, path: *const RustResolver.Path) ?RustView {
    assert(resolver.is_ready);
    assert(path.count > 0);

    if (path.count > 1) {
        if (enum_named(resolver, path)) |holder| {
            const variant = variant_named(resolver, holder, path.last()) orelse return null;
            return variant.child_first_of(.fields_named) orelse
                variant.child_first_of(.fields_unnamed);
        }
    }

    const items = switch (resolver.resolve(path)) {
        .items => |held| held,
        else => return null,
    };

    if (items.count != 1) return null;

    const item = items.held[0];
    if (item.kind != .record) return null;
    return resolver.context.view(item.node orelse return null).rust;
}

fn member_matched(resolver: *const RustResolver, pair: Pair) ?Member {
    assert(pair.child.index() > pair.parent.index());

    if (pair.parent.kind() == .field_pat) {
        return member_spelled(resolver, pair.parent) orelse shorthand_of(resolver, pair.child);
    }

    const ordinal = ordinal_of(pair) orelse return null;
    if (pair.parent.kind() == .pat_tuple) return .{ .index = ordinal };

    const path = resolver.path_named(pair.parent) orelse return null;
    if (scan.word_in(&success_variants, path.last())) return .success;
    if (ordinal == 0) return null;
    return .{ .index = ordinal - 1 };
}

fn member_spelled(resolver: *const RustResolver, holder: RustView) ?Member {
    assert(holder.kind().is_node());

    const source = resolver.context.source;
    if (holder.child_first_of(.ident)) |name| return .{ .name = name.text(source) };

    const spelled = holder.child_first_of(.index) orelse return null;

    const index = std.fmt.parseInt(u32, spelled.text(source), 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    return .{ .index = index };
}

fn ordinal_of(pair: Pair) ?u32 {
    assert(pair.child.index() > pair.parent.index());

    var children = pair.parent.children();

    for (0..children.remaining) |position| {
        const held = children.next() orelse return null;
        if (held.index() == pair.child.index()) return @intCast(position);
        if (held.kind() == .pat_rest) return null;
    }

    return null;
}

fn result_named(resolver: *const RustResolver, query: *const Method) ?RustView {
    assert(query.held.len > 0);
    assert(query.name.len > 0);

    const tables = resolver.context.tables;
    const found = tables.method_of(&.{ .held = query.held, .name = query.name }) orelse return null;
    const function = resolver.context.view(found.node).rust;
    const signature = function.child_first_of(.signature) orelse return null;
    return RustResolver.child_typed(signature);
}

fn same_member(options: struct { member: *const Member, other: *const Member }) bool {
    assert(options.member.* != .result);

    return switch (options.member.*) {
        .index => |index| options.other.* == .index and options.other.index == index,
        .name => |name| options.other.* == .name and std.mem.eql(u8, options.other.name, name),
        .result, .success => false,
    };
}

fn shorthand_of(resolver: *const RustResolver, value: RustView) ?Member {
    assert(value.kind().is_node());

    const source = resolver.context.source;

    if (value.kind() == .expr_path) {
        const path = resolver.path_named(value) orelse return null;
        return .{ .name = path.last() };
    }

    if (value.kind() != .pat_ident) return null;

    const name = value.child_first_of(.ident) orelse return null;
    return .{ .name = name.text(source) };
}

fn typed_by_path(resolver: *const RustResolver, annotation: RustView) Followed {
    assert(resolver.is_ready);
    assert(annotation.kind() == .type_path);

    const other: Followed = .{ .typed = .{ .other = annotation } };
    const path = resolver.path_named(annotation) orelse return other;

    if (std.mem.eql(u8, path.first(), self_type_name)) {
        const offset = annotation.span().offset;

        const aliased = switch (path.count) {
            1 => resolver.implementor_at(offset),
            2 => associated_type_at(resolver, offset, path.last()),
            else => null,
        };

        return .{ .alias = aliased orelse return other };
    }

    const items = switch (resolver.resolve(&path)) {
        .declared => |binding| {
            const holder = resolver.holder_of(binding) orelse return other;
            if (holder.kind() != .type_param) return other;
            return .{ .typed = .{ .parameter = holder } };
        },
        .foreign => |foreign| {
            return .{ .typed = .{ .foreign = .{ .node = annotation, .path = foreign } } };
        },
        .items => |held| held,
        .member, .module, .value => return other,
    };

    if (items.count != 1) return other;

    const item = items.held[0];
    const node = resolver.context.view(item.node orelse return other).rust;
    if (item.kind == .alias) return .{ .alias = node };
    return .{ .typed = .{ .record = .{ .fields = node, .node = annotation } } };
}

fn variant_named(resolver: *const RustResolver, holder: RustView, name: []const u8) ?RustView {
    assert(holder.kind() == .item_enum);
    assert(name.len > 0);

    var variants = holder.children_of(.variant);

    for (0..variants.remaining) |_| {
        const variant = variants.next() orelse return null;
        const named = variant.child_first_of(.ident) orelse continue;
        if (std.mem.eql(u8, named.text(resolver.context.source), name)) return variant;
    }

    return null;
}
