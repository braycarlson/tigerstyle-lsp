const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const NamePostings = @import("../../linter.zig").NamePostings;
const StaticAllocator = scylla.StaticAllocator;
const View = scylla.View;

classic_script: ?bool,
distances: []u32,
writes: NamePostings,

const DistanceIndex = @This();

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!DistanceIndex {
    assert(node_count_max > 0);

    const distances = try StaticAllocator.reserve(u32, gpa, node_count_max);
    errdefer StaticAllocator.release(u32, gpa, distances);

    const writes: NamePostings = try .init(gpa, node_count_max * 2);

    assert(distances.len == node_count_max);

    return .{ .classic_script = null, .distances = distances, .writes = writes };
}

pub fn deinit(index: *DistanceIndex, gpa: std.mem.Allocator) void {
    assert(index.distances.len > 0);

    index.writes.deinit(gpa);
    StaticAllocator.release(u32, gpa, index.distances);
    index.* = undefined;
}

pub fn clear(index: *DistanceIndex) void {
    index.classic_script = null;
    index.writes.clear();

    assert(!index.writes.is_settled());
}

pub fn distance_between(
    index: *const DistanceIndex,
    pair: *const struct { after: View, before: View },
) u32 {
    assert(pair.before.index() <= pair.after.index());
    assert(pair.before.parent().?.index() == pair.after.parent().?.index());

    const passed = index.distances[pair.after.index()] - index.distances[pair.before.index()];

    return @max(passed, 1);
}
