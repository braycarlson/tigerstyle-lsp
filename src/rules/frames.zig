const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Frame = @import("frame.zig");
const Front = scylla.Front;
const StaticAllocator = scylla.StaticAllocator;

builds: u32,
entries: []Entry,
front: ?*const Front,

const Frames = @This();

pub const Found = union(enum) {
    absent,
    built: Frame,
    unbuilt,
};

const Entry = struct {
    end: u32,
    header: u32,
    start: u32,

    const absent: Entry = .{ .end = position_none, .header = position_none, .start = 0 };

    const unbuilt: Entry = .{
        .end = position_none,
        .header = position_none,
        .start = position_none,
    };
};

const position_none: u32 = std.math.maxInt(u32);

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!Frames {
    assert(node_count_max > 0);
    assert(node_count_max < position_none);

    const entries = try StaticAllocator.reserve(Entry, gpa, node_count_max);

    assert(entries.len == node_count_max);

    return .{ .builds = 0, .entries = entries, .front = null };
}

pub fn deinit(frames: *Frames, gpa: std.mem.Allocator) void {
    assert(frames.entries.len > 0);

    StaticAllocator.release(Entry, gpa, frames.entries);
    frames.* = undefined;
}

pub fn reset(frames: *Frames, front: *const Front) void {
    const node_count = front.node_count();

    assert(node_count <= frames.entries.len);

    @memset(frames.entries[0..node_count], .unbuilt);

    frames.builds = front.builds;
    frames.front = front;
}

pub fn describes(frames: *const Frames, front: *const Front) bool {
    if (frames.front != front) return false;

    assert(front.node_count() <= frames.entries.len);

    return frames.builds == front.builds;
}

pub fn at(frames: *const Frames, node: u32) Found {
    assert(frames.front != null);
    assert(node < frames.entries.len);

    const entry = frames.entries[node];

    if (entry.header == position_none) {
        if (entry.start == position_none) return .unbuilt;
        return .absent;
    }

    assert(entry.start != position_none);

    return .{ .built = .{
        .end = if (entry.end == position_none) null else entry.end,
        .header = entry.header,
        .start = entry.start,
    } };
}

pub fn record(frames: *Frames, node: u32, frame: ?Frame) void {
    assert(node < frames.entries.len);
    assert(frames.at(node) == .unbuilt);

    const held = frame orelse {
        frames.entries[node] = .absent;

        return;
    };

    assert(held.header != position_none);
    assert(held.start != position_none);

    frames.entries[node] = .{
        .end = held.end orelse position_none,
        .header = held.header,
        .start = held.start,
    };

    assert(frames.at(node) == .built);
}
