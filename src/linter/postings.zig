const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Chains = @import("chains.zig");
const StaticAllocator = scylla.StaticAllocator;

count: u32,
rows: []u32,
settled: bool,
slots: []u32,
slots_used: u32,
starts: []u32,

const Postings = @This();
pub const slot_count = Chains.head_count;

pub fn init(gpa: std.mem.Allocator, count_max: u32) std.mem.Allocator.Error!Postings {
    assert(count_max > 0);
    assert(count_max < std.math.maxInt(u32));

    const rows = try StaticAllocator.reserve(u32, gpa, count_max);
    errdefer StaticAllocator.release(u32, gpa, rows);

    const slots = try StaticAllocator.reserve(u32, gpa, count_max);
    errdefer StaticAllocator.release(u32, gpa, slots);

    const starts = try StaticAllocator.reserve(u32, gpa, Chains.heads_for(count_max) + 2);

    assert(rows.len == slots.len);

    return .{
        .count = 0,
        .rows = rows,
        .settled = false,
        .slots = slots,
        .slots_used = Chains.heads_for(0),
        .starts = starts,
    };
}

pub fn deinit(postings: *Postings, gpa: std.mem.Allocator) void {
    assert(postings.count <= postings.rows.len);
    assert(postings.slots_used + 2 <= postings.starts.len);

    StaticAllocator.release(u32, gpa, postings.starts);
    StaticAllocator.release(u32, gpa, postings.slots);
    StaticAllocator.release(u32, gpa, postings.rows);
    postings.* = undefined;
}

pub fn clear(postings: *Postings) void {
    assert(postings.rows.len == postings.slots.len);

    postings.count = 0;
    postings.settled = false;
}

pub fn push(postings: *Postings, slot: u32) u32 {
    assert(slot < slot_count);
    assert(!postings.settled);

    const row = postings.count;

    postings.slots[row] = slot;
    postings.count += 1;

    return row;
}

pub fn settle(postings: *Postings) void {
    assert(!postings.settled);
    assert(postings.count <= postings.rows.len);

    const slots = postings.slots[0..postings.count];
    const slots_used = Chains.heads_for(postings.count);
    const starts = postings.starts[0 .. slots_used + 2];

    @memset(starts, 0);

    for (slots) |slot| starts[(slot & (slots_used - 1)) + 2] += 1;

    var before: u32 = 0;

    for (starts) |*start| {
        before += start.*;
        start.* = before;
    }

    for (slots, 0..) |slot, row| {
        const start = &starts[(slot & (slots_used - 1)) + 1];

        postings.rows[start.*] = @intCast(row);
        start.* += 1;
    }

    postings.settled = true;
    postings.slots_used = slots_used;

    assert(starts[slots_used] == postings.count);
}

pub fn of(postings: *const Postings, slot: u32) []const u32 {
    assert(slot < slot_count);
    assert(postings.settled);

    const held = slot & (postings.slots_used - 1);
    const first = postings.starts[held];
    const after = postings.starts[held + 1];

    assert(first <= after);
    assert(after <= postings.count);

    return postings.rows[first..after];
}

test "the rows of a slot are the ones that were pushed for it, in order" {
    const gpa = std.testing.allocator;
    const row_count = 4096;
    var random: std.Random.DefaultPrng = .init(1865);
    var postings: Postings = try .init(gpa, row_count);
    defer postings.deinit(gpa);

    const slots = try gpa.alloc(u32, row_count);
    defer gpa.free(slots);

    for ([_]u32{ 0, 1, 15, 16, 17, 700, row_count }) |count| {
        const spread = 1 + random.random().uintLessThan(u32, 300);

        postings.clear();

        for (slots[0..count], 0..) |*slot, row| {
            slot.* = (slot_count - 1) - random.random().uintLessThan(u32, spread);

            const pushed = postings.push(slot.*);

            try std.testing.expectEqual(row, pushed);
        }

        postings.settle();

        try std.testing.expect(postings.slots_used >= @min(count, slot_count));

        for (0..slot_count) |position| {
            try expect_rows(&postings, slots[0..count], @intCast(position));
        }
    }
}

fn expect_rows(postings: *const Postings, slots: []const u32, slot: u32) !void {
    assert(slot < slot_count);
    assert(slots.len == postings.count);

    var rows = postings.of(slot);

    for (0..rows.len) |_| {
        const row = rows[0];

        rows = rows[1..];

        if (rows.len > 0) try std.testing.expect(rows[0] > row);

        try std.testing.expectEqual(0, (slots[row] ^ slot) & (postings.slots_used - 1));
    }

    rows = postings.of(slot);

    for (slots, 0..) |held, row| {
        if (held != slot) continue;

        const found = std.mem.findScalar(u32, rows, @intCast(row));

        try std.testing.expect(found != null);

        rows = rows[found.? + 1 ..];
    }
}
