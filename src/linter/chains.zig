const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const StaticAllocator = scylla.StaticAllocator;

count: u32,
heads: []u32,
heads_used: u32,
links: []u32,
slots: []u16,

const Chains = @This();

pub const Candidates = struct {
    chains: *const Chains,
    pending: u32,
    remaining: u32,
    slot: u32,

    pub fn next(found: *Candidates) ?u32 {
        assert(found.slot < head_count);
        assert(found.remaining <= found.chains.count);

        for (0..found.remaining + 1) |_| {
            const index = found.pending;
            if (index == absent) return null;

            assert(found.remaining > 0);

            const following = found.chains.links[index];

            if (following != absent) assert(following > index);

            found.pending = following;
            found.remaining -= 1;

            if (found.chains.slots[index] == found.slot) return index;
        }

        unreachable;
    }
};

pub const absent: u32 = std.math.maxInt(u32);
pub const head_count: u32 = 1 << 15;
const heads_used_min: u32 = 1 << 4;

pub fn init(gpa: std.mem.Allocator, count_max: u32) std.mem.Allocator.Error!Chains {
    assert(count_max > 0);
    assert(count_max < absent);

    const heads = try StaticAllocator.reserve(u32, gpa, heads_for(count_max));
    errdefer StaticAllocator.release(u32, gpa, heads);

    const links = try StaticAllocator.reserve(u32, gpa, count_max);
    errdefer StaticAllocator.release(u32, gpa, links);

    const slots = try StaticAllocator.reserve(u16, gpa, count_max);

    assert(links.len == slots.len);

    return .{
        .count = 0,
        .heads = heads,
        .heads_used = heads_used_min,
        .links = links,
        .slots = slots,
    };
}

pub fn deinit(chains: *Chains, gpa: std.mem.Allocator) void {
    assert(chains.count <= chains.links.len);

    StaticAllocator.release(u16, gpa, chains.slots);
    StaticAllocator.release(u32, gpa, chains.links);
    StaticAllocator.release(u32, gpa, chains.heads);
    chains.* = undefined;
}

pub fn clear(chains: *Chains, count: u32) void {
    assert(chains.heads.len <= head_count);
    assert(count <= chains.links.len);

    chains.count = count;
    chains.heads_used = heads_for(count);

    @memset(chains.heads[0..chains.heads_used], absent);
}

pub fn heads_for(count: u32) u32 {
    assert(count < absent);

    const wanted = @max(@min(count, head_count), heads_used_min);
    const heads = std.math.ceilPowerOfTwoAssert(u32, wanted);

    assert(heads <= head_count);

    return heads;
}

pub fn link(chains: *Chains, options: struct { index: u32, slot: u32 }) void {
    assert(options.index < chains.count);
    assert(options.slot < head_count);

    const head = &chains.heads[options.slot & (chains.heads_used - 1)];

    if (head.* != absent) assert(head.* > options.index);

    chains.links[options.index] = head.*;
    chains.slots[options.index] = @intCast(options.slot);
    head.* = options.index;
}

pub fn candidates(chains: *const Chains, slot: u32) Candidates {
    assert(slot < head_count);
    assert(chains.count <= chains.links.len);
    assert(chains.heads_used <= chains.heads.len);

    return .{
        .chains = chains,
        .pending = chains.heads[slot & (chains.heads_used - 1)],
        .remaining = chains.count,
        .slot = slot,
    };
}

pub fn candidates_after(chains: *const Chains, index: u32) Candidates {
    assert(index < chains.count);
    assert(chains.count <= chains.links.len);

    return .{
        .chains = chains,
        .pending = chains.links[index],
        .remaining = chains.count - index - 1,
        .slot = chains.slots[index],
    };
}

test "a chain yields the indexes of its slot and no other, whatever the size of the table" {
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(1889);
    const count_max = 4_096;
    var chains: Chains = try .init(gpa, count_max);
    defer chains.deinit(gpa);

    for ([_]u32{ 1, 5, 16, 17, 100, 1_000, count_max }) |count| {
        const slot_max = random.random().intRangeAtMost(u32, 1, head_count);
        var slots: [count_max]u32 = undefined;

        for (slots[0..count]) |*slot| slot.* = random.random().uintLessThan(u32, slot_max);

        chains.clear(count);

        for (1..count + 1) |behind| {
            const index: u32 = @intCast(count - behind);

            chains.link(.{ .index = index, .slot = slots[index] });
        }

        for (0..32) |_| {
            const first = random.random().uintLessThan(u32, count);
            var found = chains.candidates(slots[first]);
            var following = chains.candidates_after(first);

            for (slots[0..count], 0..) |slot, position| {
                if (slot != slots[first]) continue;

                const index: u32 = @intCast(position);
                const next = found.next();

                try std.testing.expectEqual(index, next);

                if (index > first) {
                    const after = following.next();

                    try std.testing.expectEqual(index, after);
                }
            }

            const rest = found.next();
            const rest_after = following.next();

            try std.testing.expectEqual(null, rest);
            try std.testing.expectEqual(null, rest_after);
        }
    }
}
