const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const support = @import("support.zig");
const ArrayType = scylla.ArrayType;
const Chains = @import("../linter.zig").Chains;
const Context = @import("context.zig");
const Front = scylla.Front;
const Span = scylla.Span;
const View = scylla.View;

chains: Chains,
entries: ArrayType(Entry),
front: ?*const Front,

const CallbackNames = @This();

pub const Entry = struct {
    name: Span,
    node: ?u32,
    owner: u32,
};

pub const Key = struct {
    name: []const u8,
    owner: u32 = owner_file,

    fn slot(key: *const Key) u32 {
        assert(key.name.len > 0);

        var hasher: std.hash.Fnv1a_32 = .init();

        hasher.update(key.name);
        hasher.update(std.mem.asBytes(&key.owner));

        const held = hasher.final() % Chains.head_count;

        assert(held < Chains.head_count);

        return held;
    }
};

pub const owner_file: u32 = std.math.maxInt(u32);
const entries_per_node: u32 = 2;

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!CallbackNames {
    assert(node_count_max > 0);
    assert(node_count_max < @divFloor(std.math.maxInt(u32), entries_per_node));

    const entry_count_max = node_count_max * entries_per_node;
    var chains: Chains = try .init(gpa, entry_count_max);
    errdefer chains.deinit(gpa);

    return .{ .chains = chains, .entries = try .init(gpa, entry_count_max), .front = null };
}

pub fn deinit(names: *CallbackNames, gpa: std.mem.Allocator) void {
    assert(names.entries.capacity() == names.chains.links.len);

    names.entries.deinit(gpa);
    names.chains.deinit(gpa);
    names.* = undefined;
}

pub fn reset(names: *CallbackNames) void {
    names.front = null;

    assert(names.entries.capacity() > 0);
}

pub fn ensure(names: *CallbackNames, context: *const Context) void {
    assert(context.source.len <= std.math.maxInt(u32));

    if (names.front) |held| {
        assert(held == context.front);

        return;
    }

    names.entries.clear();
    names.file_aliases_collect(context);

    if (context.front.language == .zig) names.members_collect(context);

    names.called_collect(context);

    const count = names.entries.count();

    names.chains.clear(count);

    for (1..count + 1) |behind| {
        const index: u32 = @intCast(count - behind);
        const entry = names.entries.get(index);
        const key: Key = .{ .name = context.span_text(entry.name), .owner = entry.owner };

        names.chains.link(.{ .index = index, .slot = key.slot() });
    }

    names.front = context.front;
}

fn file_aliases_collect(names: *CallbackNames, context: *const Context) void {
    assert(names.front == null);
    assert(names.entries.empty());

    var candidates = support.alias_candidates(context);

    for (0..context.front.node_count()) |_| {
        const held = candidates.next() orelse break;
        const name = support.callback_alias_name(context, held) orelse continue;

        names.push(context, name, .{ .node = held.index(), .owner = owner_file });
    }
}

fn members_collect(names: *CallbackNames, context: *const Context) void {
    assert(names.front == null);
    assert(context.front.language == .zig);

    for (context.front.nodes_of(.declaration)) |position| {
        const held = context.view(position);
        const owner = struct_alias_owner(held) orelse continue;
        const name = support.callback_alias_name(context, held) orelse continue;

        names.push(context, name, .{ .node = position, .owner = owner.index() });
    }
}

fn struct_alias_owner(view: View) ?View {
    assert(view == .zig);
    assert(view.category() == .declaration);

    if (view.zig.kind() != .var_decl) return null;

    const declaration = view.as_declaration() orelse return null;
    if (!declaration.is_constant()) return null;

    const parent = view.parent() orelse return null;
    if (parent.category() != .@"struct") return null;
    return parent;
}

fn called_collect(names: *CallbackNames, context: *const Context) void {
    assert(names.front == null);

    var called = support.called_types(context);

    for (0..context.front.node_count()) |_| {
        const name = called.next() orelse break;

        names.push(context, name, .{ .node = null, .owner = owner_file });
    }
}

fn push(
    names: *CallbackNames,
    context: *const Context,
    name: []const u8,
    declared: struct { node: ?u32, owner: u32 },
) void {
    assert(name.len > 0);
    assert(!names.entries.full());
    if (declared.node) |node| assert(node < context.front.node_count());

    const offset = @intFromPtr(name.ptr) - @intFromPtr(context.source.ptr);

    assert(offset + name.len <= context.source.len);

    names.entries.push(.{
        .name = .{ .length = @intCast(name.len), .offset = @intCast(offset) },
        .node = declared.node,
        .owner = declared.owner,
    });
}

pub fn entry_at(names: *const CallbackNames, index: u32) Entry {
    assert(names.front != null);
    assert(index < names.entries.count());

    return names.entries.get(index);
}

pub fn first(names: *const CallbackNames, key: *const Key) ?u32 {
    const front = names.front.?;

    assert(key.name.len > 0);
    if (key.owner != owner_file) assert(key.owner < front.node_count());

    var candidates = names.chains.candidates(key.slot());

    for (0..names.entries.count()) |_| {
        const index = candidates.next() orelse return null;
        const entry = names.entries.get(index);
        if (entry.owner != key.owner) continue;
        if (std.mem.eql(u8, entry.name.text(front.source), key.name)) return index;
    }

    return null;
}
