const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Front = scylla.Front;
const StaticAllocator = scylla.StaticAllocator;

builds: u32,
front: ?*const Front,
levels: []Level,
links: []u32,
settled: []bool,
standings: []Standing,

const NestingLevels = @This();

pub const Level = struct {
    chains: bool,
    counts: bool,
    grounded: bool,
    header: ?u32,
    outer: [State.count]u32,
    resets: bool,
};

pub const Standing = enum(u8) {
    statement,
    unknown,
    value,
};

pub const State = struct {
    chained: bool,
    handled: bool,

    pub const count = 4;

    pub fn index(state: State) u32 {
        const position = @as(u32, @intFromBool(state.chained)) * 2 + @intFromBool(state.handled);

        assert(position < count);

        return position;
    }

    pub fn of(position: u32) State {
        assert(position < count);

        const state: State = .{ .chained = position >= 2, .handled = position % 2 == 1 };

        assert(state.index() == position);

        return state;
    }
};

const node_none: u32 = std.math.maxInt(u32);

pub fn init(
    gpa: std.mem.Allocator,
    node_count_max: u32,
) std.mem.Allocator.Error!NestingLevels {
    assert(node_count_max > 0);
    assert(node_count_max < node_none);

    const levels = try StaticAllocator.reserve(Level, gpa, node_count_max);
    errdefer StaticAllocator.release(Level, gpa, levels);

    const links = try StaticAllocator.reserve(u32, gpa, node_count_max);
    errdefer StaticAllocator.release(u32, gpa, links);

    const settled = try StaticAllocator.reserve(bool, gpa, node_count_max);
    errdefer StaticAllocator.release(bool, gpa, settled);

    const standings = try StaticAllocator.reserve(Standing, gpa, node_count_max);

    assert(standings.len == levels.len);

    return .{
        .builds = 0,
        .front = null,
        .levels = levels,
        .links = links,
        .settled = settled,
        .standings = standings,
    };
}

pub fn deinit(nesting: *NestingLevels, gpa: std.mem.Allocator) void {
    assert(nesting.levels.len == nesting.links.len);
    assert(nesting.levels.len == nesting.settled.len);
    assert(nesting.levels.len == nesting.standings.len);

    StaticAllocator.release(Standing, gpa, nesting.standings);
    StaticAllocator.release(bool, gpa, nesting.settled);
    StaticAllocator.release(u32, gpa, nesting.links);
    StaticAllocator.release(Level, gpa, nesting.levels);
    nesting.* = undefined;
}

pub fn reset(nesting: *NestingLevels, front: *const Front) void {
    const node_count = front.node_count();

    assert(node_count <= nesting.levels.len);

    @memset(nesting.settled[0..node_count], false);
    @memset(nesting.standings[0..node_count], .unknown);

    nesting.builds = front.builds;
    nesting.front = front;
}

pub fn describes(nesting: *const NestingLevels, front: *const Front) bool {
    if (nesting.front != front) return false;

    assert(front.node_count() <= nesting.levels.len);

    return nesting.builds == front.builds;
}

pub fn at(nesting: *const NestingLevels, node: u32) ?*const Level {
    assert(nesting.front != null);
    assert(node < nesting.levels.len);

    if (!nesting.settled[node]) return null;
    return &nesting.levels[node];
}

pub fn below(nesting: *const NestingLevels, node: u32) ?u32 {
    assert(node < nesting.links.len);
    assert(!nesting.settled[node]);

    const linked = nesting.links[node];
    if (linked == node_none) return null;

    assert(linked > node);

    return linked;
}

pub fn link(nesting: *NestingLevels, node: u32, child: ?u32) void {
    assert(node < nesting.links.len);
    assert(!nesting.settled[node]);
    if (child) |held| assert(held > node);

    nesting.links[node] = child orelse node_none;
}

pub fn settle(nesting: *NestingLevels, node: u32, level: *const Level) void {
    assert(node < nesting.levels.len);
    assert(!nesting.settled[node]);

    nesting.levels[node] = level.*;
    nesting.settled[node] = true;
}

pub fn stand(nesting: *NestingLevels, node: u32, standing: Standing) void {
    assert(node < nesting.standings.len);
    assert(nesting.standings[node] == .unknown);
    assert(standing != .unknown);

    nesting.standings[node] = standing;
}

pub fn standing_of(nesting: *const NestingLevels, node: u32) Standing {
    assert(nesting.front != null);
    assert(node < nesting.standings.len);

    return nesting.standings[node];
}

test "a state survives the trip through its position" {
    for (0..State.count) |position| {
        try std.testing.expectEqual(position, State.of(@intCast(position)).index());
    }

    const chained: State = .{ .chained = true, .handled = false };
    const handled: State = .{ .chained = false, .handled = true };

    try std.testing.expect(chained.index() != handled.index());
}
