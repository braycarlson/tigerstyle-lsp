const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming_support = @import("support.zig");
const Context = @import("../context.zig");
const Span = scylla.Span;
const View = scylla.View;

names: Names,
overflowed: bool,
state: State,
write_count: u32,
writes: [write_count_max]u32,

const RustWrites = @This();
pub const Query = struct { after: u32, end: u32, owner: View };
const Extent = struct { end: u32, start: u32 };
const Names = std.bit_set.Array(usize, name_slot_count);
const State = enum { collected, uncollected };
const climb_depth_max: u32 = 64;
const name_slot_count: u32 = 1 << 12;
const target_count_max: u32 = 8;
const write_count_max: u32 = 1 << 10;

pub const empty: RustWrites = .{
    .names = .empty,
    .overflowed = false,
    .state = .uncollected,
    .write_count = 0,
    .writes = undefined,
};

pub fn assigns_in_a_macro(
    writes: *RustWrites,
    context: *const Context,
    name: []const u8,
    query: Query,
) bool {
    assert(context.front.language == .rust);
    assert(name.len > 0);

    writes.collect(context);

    if (!writes.names.isSet(slot_of(name))) return false;
    if (writes.overflowed) return true;

    for (writes.writes[0..writes.write_count]) |index| {
        const token = context.tokens[index];
        if (token.offset < query.after) continue;
        if (token.offset >= query.end) return false;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const function = context.function_at(token.offset) orelse continue;
        if (function.index() == query.owner.index()) return true;
    }

    return false;
}

pub fn is_target(context: *const Context, node: u32) bool {
    assert(context.front.language == .rust);

    if (node >= context.front.node_count()) return false;

    var current = context.view(node).rust;

    for (0..climb_depth_max) |_| {
        const parent = current.parent() orelse return false;

        assert(parent.index() < current.index());

        const first = parent.child_first() orelse return false;
        const leads = first.index() == current.index();

        switch (parent.kind()) {
            .expr_assign => return leads,
            .expr_binary => return leads and compounds(context, current.span()),
            .expr_call => if (leads) return false,
            .expr_array,
            .expr_group,
            .expr_paren,
            .expr_path,
            .expr_struct,
            .expr_tuple,
            .field_value,
            .path,
            .path_segment,
            => {},
            else => return false,
        }

        current = parent;
    }

    return false;
}

fn compounds(context: *const Context, target: Span) bool {
    assert(target.length > 0);
    assert(target.end() <= context.source.len);

    const operator = context.lexer_index_from(target.end());
    const held = context.significant_from_hint(.{
        .hint = operator,
        .offset = target.end(),
    }) orelse return false;

    return naming_support.assigns(context.text(context.tokens[held]));
}

fn collect(writes: *RustWrites, context: *const Context) void {
    assert(context.front.language == .rust);
    assert(writes.write_count <= write_count_max);

    if (writes.state == .collected) return;

    const openers = context.macro_openers;

    writes.state = .collected;

    if (openers.overflowed) {
        writes.names = .full;
        writes.overflowed = true;

        return;
    }

    var covered: u32 = 0;

    for (openers.indexes[0..openers.count]) |open| {
        if (open < covered) continue;

        const close = context.pairs.partner_of(open) orelse continue;

        assert(close > open);

        writes.extent_collect(context, .{ .end = close, .start = open + 1 });
        covered = close;
    }

    assert(writes.state == .collected);
}

fn extent_collect(writes: *RustWrites, context: *const Context, extent: Extent) void {
    assert(extent.start <= extent.end);
    assert(extent.end <= context.tokens.len);

    for (context.tokens[extent.start..extent.end], extent.start..) |token, position| {
        if (token.kind != .identifier) continue;

        const index: u32 = @intCast(position);
        if (!assigns_at(context, .{ .index = index, .last = extent.end })) continue;

        writes.names.set(slot_of(context.text(token)));

        if (writes.write_count == write_count_max) {
            writes.overflowed = true;

            continue;
        }

        writes.writes[writes.write_count] = index;
        writes.write_count += 1;
    }
}

fn assigns_at(context: *const Context, options: struct { index: u32, last: u32 }) bool {
    assert(options.index < options.last);
    assert(options.last <= context.tokens.len);

    const start = targets_start(context, options.index);

    const end = past_targets(context, .{
        .index = options.index,
        .last = options.last,
    }) orelse return false;

    const grouped = encloses_the_targets(context, .{ .end = end, .start = start });
    const operator = if (grouped) end + 1 else end;
    if (operator >= options.last) return false;
    if (!naming_support.assigns(context.text(context.tokens[operator]))) return false;
    return naming_support.opens_a_statement(context, if (grouped) start - 1 else start);
}

fn encloses_the_targets(context: *const Context, options: struct { end: u32, start: u32 }) bool {
    assert(options.start < options.end);
    assert(options.end < context.tokens.len);

    if (options.start == 0) return false;
    if (!context.tokens[options.end].closes_a_group()) return false;
    return context.pairs.partner_of(options.end) == options.start - 1;
}

fn past_targets(context: *const Context, options: struct { index: u32, last: u32 }) ?u32 {
    const tokens = context.tokens;

    assert(options.index < options.last);
    assert(options.last <= tokens.len);

    var cursor = options.index + 1;

    for (0..target_count_max) |_| {
        if (cursor >= options.last) return null;

        if (!tokens[cursor].is_punctuation(.comma)) {
            assert(cursor > options.index);

            return cursor;
        }

        if (cursor + 1 >= options.last) return null;
        if (tokens[cursor + 1].kind != .identifier) return null;

        cursor += 2;
    }

    return null;
}

fn slot_of(name: []const u8) u32 {
    assert(name.len > 0);

    const slot = std.hash.Fnv1a_32.hash(name) % name_slot_count;

    assert(slot < name_slot_count);

    return slot;
}

fn targets_start(context: *const Context, index: u32) u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);

    var first = index;

    for (0..target_count_max) |_| {
        if (first < 2) return first;
        if (!tokens[first - 1].is_punctuation(.comma)) return first;
        if (tokens[first - 2].kind != .identifier) return first;

        first -= 2;
    }

    assert(first <= index);

    return first;
}
