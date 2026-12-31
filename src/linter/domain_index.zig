const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Capacity = scylla.Front.Capacity;
const NamePostings = @import("name_postings.zig");
const StandingProofs = @import("standing_proofs.zig");
const StaticAllocator = scylla.StaticAllocator;

lists: std.EnumArray(Role, NamePostings),
proofs: StandingProofs,
readings: []Reading,

const DomainIndex = @This();

pub const Reading = enum(u32) {
    released,
    unknown,
    untyped,
    _,

    const container_first = 3;

    pub fn of(container: u32) Reading {
        assert(container < std.math.maxInt(u32) - container_first);

        return @fromBackingInt(container + container_first);
    }

    pub fn passes(reading: Reading, container: u32) bool {
        assert(container < std.math.maxInt(u32) - container_first);

        return switch (reading) {
            .released => true,
            .unknown, .untyped => false,
            _ => reading != Reading.of(container),
        };
    }
};

pub const Role = enum {
    asserted,
    compared,
    guarded,
    mentioned,
    narrowed,
    read,
    written,
};

pub fn init(
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!DomainIndex {
    assert(capacity.node_count_max > 0);
    assert(capacity.token_count_max > 0);

    const readings = try StaticAllocator.reserve(Reading, gpa, capacity.token_count_max);
    errdefer StaticAllocator.release(Reading, gpa, readings);

    var index: DomainIndex = .{
        .lists = .initUndefined(),
        .proofs = try .init(gpa, capacity.node_count_max),
        .readings = readings,
    };

    errdefer index.proofs.deinit(gpa);

    var made: u32 = 0;
    errdefer for (index.lists.values[0..made]) |*list| list.deinit(gpa);

    for (&index.lists.values) |*list| {
        list.* = try .init(gpa, capacity.node_count_max);
        made += 1;
    }

    assert(made == index.lists.values.len);

    return index;
}

pub fn deinit(index: *DomainIndex, gpa: std.mem.Allocator) void {
    assert(index.lists.values[0].positions.len == index.proofs.rows.len);

    for (&index.lists.values) |*list| list.deinit(gpa);

    index.proofs.deinit(gpa);
    StaticAllocator.release(Reading, gpa, index.readings);
    index.* = undefined;
}

pub fn reset(index: *DomainIndex) void {
    for (&index.lists.values) |*list| list.clear();

    index.proofs.clear();

    assert(!index.proofs.settled);
}
