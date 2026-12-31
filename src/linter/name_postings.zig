const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Postings = @import("postings.zig");
const StaticAllocator = scylla.StaticAllocator;

overflowed: bool,
positions: []u32,
postings: Postings,

const NamePostings = @This();

const Listed = struct {
    positions: []const u32,
    rows: []const u32,
};

pub const Positions = union(enum) {
    every: Range,
    listed: Listed,

    pub fn next(positions: *Positions) ?u32 {
        switch (positions.*) {
            .every => |*range| {
                assert(range.first <= range.limit);

                if (range.first == range.limit) return null;

                const position = range.first;

                range.first += 1;

                return position;
            },
            .listed => |*listed| {
                const rows = listed.rows;

                assert(rows.len <= listed.positions.len);

                if (rows.len == 0) return null;

                listed.rows = rows[1..];

                return listed.positions[rows[0]];
            },
        }
    }

    pub fn next_last(positions: *Positions) ?u32 {
        switch (positions.*) {
            .every => |*range| {
                assert(range.first <= range.limit);

                if (range.first == range.limit) return null;

                range.limit -= 1;

                return range.limit;
            },
            .listed => |*listed| {
                const rows = listed.rows;

                assert(rows.len <= listed.positions.len);

                if (rows.len == 0) return null;

                listed.rows = rows[0 .. rows.len - 1];

                return listed.positions[rows[rows.len - 1]];
            },
        }
    }

    pub fn remaining(positions: *const Positions) u32 {
        const count: u32 = switch (positions.*) {
            .every => |range| range.limit - range.first,
            .listed => |listed| @intCast(listed.rows.len),
        };

        if (positions.* == .listed) assert(count <= positions.listed.positions.len);

        return count;
    }
};

pub const Range = struct {
    first: u32,
    limit: u32,
};

const Search = struct {
    position: u32,
    positions: []const u32,

    fn precedes(search: Search, row: u32) bool {
        assert(row < search.positions.len);

        return search.positions[row] < search.position;
    }
};

pub fn init(gpa: std.mem.Allocator, count_max: u32) std.mem.Allocator.Error!NamePostings {
    assert(count_max > 0);

    var postings: Postings = try .init(gpa, count_max);
    errdefer postings.deinit(gpa);

    const positions = try StaticAllocator.reserve(u32, gpa, count_max);

    assert(positions.len == postings.rows.len);

    return .{ .overflowed = false, .positions = positions, .postings = postings };
}

pub fn deinit(named: *NamePostings, gpa: std.mem.Allocator) void {
    assert(named.positions.len == named.postings.rows.len);

    StaticAllocator.release(u32, gpa, named.positions);
    named.postings.deinit(gpa);
    named.* = undefined;
}

pub fn clear(named: *NamePostings) void {
    named.overflowed = false;
    named.postings.clear();

    assert(!named.is_settled());
}

pub fn is_settled(named: *const NamePostings) bool {
    assert(named.postings.count <= named.positions.len);

    return named.postings.settled;
}

pub fn push(named: *NamePostings, name: []const u8, position: u32) void {
    assert(name.len > 0);
    assert(!named.is_settled());

    if (named.postings.count == named.positions.len) {
        named.overflowed = true;

        return;
    }

    const row = named.postings.push(slot_of(name));

    if (row > 0) assert(named.positions[row - 1] <= position);

    named.positions[row] = position;
}

pub fn settle(named: *NamePostings) void {
    assert(!named.is_settled());

    named.postings.settle();

    assert(named.is_settled());
}

pub fn of(named: *const NamePostings, name: []const u8, range: Range) Positions {
    assert(name.len > 0);
    assert(named.is_settled());
    assert(range.first <= range.limit);

    if (named.overflowed) return .{ .every = range };

    const positions = named.positions[0..named.postings.count];
    const rows = named.postings.of(slot_of(name));
    const lowest: Search = .{ .position = range.first, .positions = positions };
    const highest: Search = .{ .position = range.limit, .positions = positions };
    const first = std.sort.partitionPoint(u32, rows, lowest, Search.precedes);
    const after = std.sort.partitionPoint(u32, rows, highest, Search.precedes);

    assert(first <= after);

    return .{ .listed = .{ .positions = positions, .rows = rows[first..after] } };
}

fn slot_of(name: []const u8) u32 {
    assert(name.len > 0);

    const slot = std.hash.Fnv1a_32.hash(name) % Postings.slot_count;

    assert(slot < Postings.slot_count);

    return slot;
}

test "the positions of a name hold every one pushed for it inside the range" {
    const gpa = std.testing.allocator;
    const pushed_max = 2048;
    var random: std.Random.DefaultPrng = .init(1871);
    var named: NamePostings = try .init(gpa, pushed_max);
    defer named.deinit(gpa);

    const pushed = try gpa.alloc(Pushed, pushed_max);
    defer gpa.free(pushed);

    for ([_]u32{ 0, 1, 90, pushed_max }) |count| {
        named.clear();

        var position: u32 = 0;

        for (pushed[0..count]) |*held| {
            var buffer: [16]u8 = undefined;

            position += random.random().uintLessThan(u32, 3);
            held.* = .{ .name = random.random().uintLessThan(u32, 40), .position = position };
            named.push(try std.mem.print(&buffer, "name_{d}", .{held.name}), position);
        }

        named.settle();

        try std.testing.expect(!named.overflowed);

        for (0..400) |_| {
            const first = random.random().uintAtMost(u32, position);
            const limit = first + random.random().uintAtMost(u32, position + 1 - first);
            const name = random.random().uintLessThan(u32, 40);

            try expect_positions(&named, pushed[0..count], name, .{
                .first = first,
                .limit = limit,
            });
        }
    }
}

const Pushed = struct {
    name: u32,
    position: u32,
};

fn expect_positions(
    named: *const NamePostings,
    pushed: []const Pushed,
    name: u32,
    range: Range,
) !void {
    assert(range.first <= range.limit);
    assert(named.postings.count == pushed.len);
    assert(named.is_settled());

    var buffer: [16]u8 = undefined;
    const slot = slot_of(try std.mem.print(&buffer, "name_{d}", .{name}));
    var forwards = named.of(try std.mem.print(&buffer, "name_{d}", .{name}), range);
    var backwards = forwards;
    const slots_used = named.postings.slots_used;
    var expected: u32 = 0;

    for (pushed) |held| {
        const other = slot_of(try std.mem.print(&buffer, "name_{d}", .{held.name}));
        if (other % slots_used != slot % slots_used) continue;
        if (held.position < range.first) continue;
        if (held.position >= range.limit) continue;

        const found = forwards.next();

        try std.testing.expectEqual(held.position, found);

        expected += 1;
    }

    const after = forwards.next();

    try std.testing.expectEqual(null, after);
    try std.testing.expectEqual(expected, backwards.remaining());

    for (0..pushed.len) |index| {
        const held = pushed[pushed.len - 1 - index];
        const other = slot_of(try std.mem.print(&buffer, "name_{d}", .{held.name}));
        if (other % slots_used != slot % slots_used) continue;
        if (held.position < range.first) continue;
        if (held.position >= range.limit) continue;

        const found = backwards.next_last();

        try std.testing.expectEqual(held.position, found);
    }

    const before = backwards.next_last();

    try std.testing.expectEqual(null, before);
}

test "every position of the range is a candidate once the memory is full" {
    const gpa = std.testing.allocator;
    var named: NamePostings = try .init(gpa, 2);
    defer named.deinit(gpa);

    named.clear();
    named.push("first", 4);
    named.push("second", 5);
    named.push("third", 6);
    named.settle();

    var forwards = named.of("third", .{ .first = 3, .limit = 6 });
    var backwards = named.of("third", .{ .first = 3, .limit = 6 });

    try std.testing.expect(named.overflowed);
    try std.testing.expectEqual(3, forwards.remaining());

    for ([_]u32{ 3, 4, 5 }) |position| {
        const found = forwards.next();
        const mirrored = backwards.next_last();

        try std.testing.expectEqual(position, found);
        try std.testing.expectEqual(8 - position, mirrored);
    }

    const after = forwards.next();
    const before = backwards.next_last();

    try std.testing.expectEqual(null, after);
    try std.testing.expectEqual(null, before);
}
