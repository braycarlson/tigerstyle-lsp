const std = @import("std");
const assert = std.debug.assert;
const remote_domains = @import("assertion.zig").remote_domains;
const Item = remote_domains.Item;
const NameText = remote_domains.NameText;
const Query = remote_domains.Query;
const RecentType = @import("recent.zig").RecentType;

pushed: [pushed_count_max]Pushed,
pushed_count: u32,
rows: RecentType(Key, Row),

const CalleeVerdicts = @This();

pub const Key = struct {
    depth: u32,
    function: u32,
    parameter: u32,
    query: Query,
};

const Pushed = struct {
    forced: NameText,
    method: bool,
    path: NameText,
    position: u32,
    query: Query,
    scope: u32,

    fn at_depth(pushed: *const Pushed, depth: u32) Item {
        assert(depth > 0);
        assert(pushed.path.length > 0);

        return .{
            .depth = depth,
            .forced = pushed.forced,
            .from = .empty,
            .method = pushed.method,
            .path = pushed.path,
            .position = pushed.position,
            .query = pushed.query,
            .scope = pushed.scope,
            .specifier = .empty,
        };
    }

    fn of(item: *const Item) Pushed {
        assert(item.from.length == 0);
        assert(item.path.length > 0);

        return .{
            .forced = item.forced,
            .method = item.method,
            .path = item.path,
            .position = item.position,
            .query = item.query,
            .scope = item.scope,
        };
    }
};

const Repeated = struct {
    accepted: bool,
    forced: bool,
    item_count: u32,
};

const Row = struct {
    accepted: bool,
    first: u32,
    forced: bool,
    item_count: u32,
};

const pushed_count_max: u32 = 4 * remote_domains.item_count_max;

pub fn reset(verdicts: *CalleeVerdicts) void {
    verdicts.pushed_count = 0;
    verdicts.rows.count = 0;
    verdicts.rows.step = 0;

    assert(verdicts.rows.count == 0);
}

pub fn put(
    verdicts: *CalleeVerdicts,
    key: *const Key,
    outcome: struct { accepted: bool, forced: bool },
    items: []const Item,
) void {
    assert(key.function > 0);
    assert(items.len <= pushed_count_max);

    for (items) |*item| {
        const stays_local = item.from.length == 0 and item.specifier.length == 0;
        const follows = item.depth == key.depth + 1 and !item.fanned;
        const repeatable = stays_local and follows;
        if (!repeatable) return;
    }

    const row: Row = .{
        .accepted = outcome.accepted,
        .first = verdicts.pushed_count,
        .forced = outcome.forced,
        .item_count = @intCast(items.len),
    };

    for (items) |*item| {
        verdicts.pushed[verdicts.pushed_count % pushed_count_max] = .of(item);
        verdicts.pushed_count += 1;
    }

    if (verdicts.rows.find(key.*)) |held| {
        held.* = row;
    } else {
        _ = verdicts.rows.insert(key.*, row);
    }
}

pub fn repeated(verdicts: *CalleeVerdicts, key: *const Key, free: []Item) ?Repeated {
    assert(key.function > 0);
    assert(verdicts.pushed_count < std.math.maxInt(u32) - pushed_count_max);

    const row = verdicts.rows.find(key.*) orelse return null;
    if (row.item_count > free.len) return null;

    if (row.item_count > 0) {
        if (verdicts.pushed_count - row.first > pushed_count_max) return null;
    }

    for (free[0..row.item_count], row.first..) |*item, position| {
        item.* = verdicts.pushed[position % pushed_count_max].at_depth(key.depth + 1);
    }

    return .{ .accepted = row.accepted, .forced = row.forced, .item_count = row.item_count };
}

fn key_expected(round: u32) Key {
    assert(round < 1000);

    return .{ .depth = 2, .function = round + 1, .parameter = 0, .query = .accepts };
}

fn item_expected(options: struct { index: u32, round: u32 }) Item {
    assert(options.index < 4);
    assert(options.round < 1000);

    const names = [_][]const u8{ "held", "held.run", "run", "first" };

    return .{
        .depth = 3,
        .forced = if (options.index == 2) NameText.from("size").? else .empty,
        .from = .empty,
        .method = options.index == 1,
        .path = NameText.from(names[(options.round + options.index) % names.len]).?,
        .position = options.index,
        .query = if (options.index == 3) .structure else .accepts,
        .scope = options.round,
        .specifier = .empty,
    };
}

test "a verdict is repeated with its items until those of others take their place" {
    var free: [4]Item = undefined;
    var items: [4]Item = undefined;
    var verdicts: CalleeVerdicts = undefined;

    verdicts.reset();

    for (0..200) |round| {
        const newest: u32 = @intCast(round);

        for (&items, 0..) |*item, index| {
            item.* = item_expected(.{ .index = @intCast(index), .round = newest });
        }

        verdicts.put(
            &key_expected(newest),
            .{ .accepted = newest % 2 == 0, .forced = newest % 3 == 0 },
            items[0 .. newest % 5],
        );

        for (0..newest + 1) |earlier| {
            const place: u32 = @intCast(earlier);
            const key = key_expected(place);

            const found = verdicts.repeated(&key, &free) orelse {
                try std.testing.expect(place + 32 <= newest);

                continue;
            };

            try std.testing.expectEqual(place % 5, found.item_count);
            try std.testing.expectEqual(place % 2 == 0, found.accepted);
            try std.testing.expectEqual(place % 3 == 0, found.forced);

            for (free[0..found.item_count], 0..) |*item, index| {
                const expected = item_expected(.{ .index = @intCast(index), .round = place });

                try std.testing.expectEqualStrings(expected.path.slice(), item.path.slice());
                try std.testing.expectEqualStrings(expected.forced.slice(), item.forced.slice());
                try std.testing.expectEqual(expected.depth, item.depth);
                try std.testing.expectEqual(expected.method, item.method);
                try std.testing.expectEqual(expected.position, item.position);
                try std.testing.expectEqual(expected.query, item.query);
                try std.testing.expectEqual(expected.scope, item.scope);
            }

            if (found.item_count == 0) continue;

            const refused = verdicts.repeated(&key, free[0 .. found.item_count - 1]);

            try std.testing.expectEqual(null, refused);
        }
    }
}

test "a verdict whose items lie in another file is not kept" {
    const key = key_expected(1);
    var item = item_expected(.{ .index = 0, .round = 1 });
    var verdicts: CalleeVerdicts = undefined;

    verdicts.reset();
    item.specifier.length = 1;
    verdicts.put(&key, .{ .accepted = true, .forced = false }, &.{item});

    var free: [1]Item = undefined;
    const elsewhere = verdicts.repeated(&key, &free);

    try std.testing.expectEqual(null, elsewhere);

    item.specifier.length = 0;
    verdicts.put(&key, .{ .accepted = true, .forced = false }, &.{item});

    const local = verdicts.repeated(&key, &free);

    try std.testing.expect(local != null);
}
