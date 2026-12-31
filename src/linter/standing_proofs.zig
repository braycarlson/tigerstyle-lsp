const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const StaticAllocator = scylla.StaticAllocator;

count: u32,
rows: []Row,
settled: bool,

const StandingProofs = @This();

pub const Proof = struct {
    key: u64,
    parent: u32,
    stands_from: u32,
    stands_until: u32,
    strength: u64,
};

pub const Query = struct {
    key: u64,
    offset: u32,
    within: u32,

    fn reaches(query: Query, row: Row) bool {
        assert(row.proof.stands_from < row.proof.stands_until);

        if (row.proof.key != query.key) return row.proof.key < query.key;
        return row.proof.stands_from <= query.offset;
    }
};

const Row = struct {
    outward: u32,
    proof: Proof,

    fn precedes(_: void, first: Row, second: Row) bool {
        assert(first.proof.stands_from < first.proof.stands_until);
        assert(second.proof.stands_from < second.proof.stands_until);

        if (first.proof.key != second.proof.key) return first.proof.key < second.proof.key;

        if (first.proof.stands_from != second.proof.stands_from) {
            return first.proof.stands_from < second.proof.stands_from;
        }

        return first.proof.stands_until > second.proof.stands_until;
    }
};

const row_none: u32 = std.math.maxInt(u32);

pub fn init(gpa: std.mem.Allocator, count_max: u32) std.mem.Allocator.Error!StandingProofs {
    assert(count_max > 0);
    assert(count_max < row_none);

    const rows = try StaticAllocator.reserve(Row, gpa, count_max);

    assert(rows.len == count_max);

    return .{ .count = 0, .rows = rows, .settled = false };
}

pub fn deinit(proofs: *StandingProofs, gpa: std.mem.Allocator) void {
    assert(proofs.count <= proofs.rows.len);

    StaticAllocator.release(Row, gpa, proofs.rows);
    proofs.* = undefined;
}

pub fn clear(proofs: *StandingProofs) void {
    assert(proofs.rows.len > 0);

    proofs.count = 0;
    proofs.settled = false;
}

pub fn push(proofs: *StandingProofs, proof: *const Proof) void {
    assert(proof.stands_from < proof.stands_until);
    assert(proof.strength > 0);
    assert(!proofs.settled);

    proofs.rows[proofs.count] = .{ .outward = row_none, .proof = proof.* };
    proofs.count += 1;
}

pub fn settle(proofs: *StandingProofs) void {
    assert(proofs.count <= proofs.rows.len);
    assert(!proofs.settled);

    const rows = proofs.rows[0..proofs.count];

    std.sort.pdq(Row, rows, {}, Row.precedes);

    for (rows, 0..) |*row, index| join_outward(rows[0..index], row);

    proofs.settled = true;
}

fn join_outward(before: []const Row, row: *Row) void {
    assert(before.len < row_none);
    assert(row.outward == row_none);

    if (before.len == 0) return;

    const proof = &row.proof;
    var position: u32 = @intCast(before.len - 1);

    if (before[position].proof.key != proof.key) return;

    for (0..before.len) |_| {
        const above = &before[position];

        assert(above.proof.key == proof.key);

        if (above.proof.stands_until > proof.stands_from) {
            if (above.proof.parent != proof.parent) {
                row.outward = position;

                return;
            }

            proof.strength = @max(proof.strength, above.proof.strength);
            row.outward = above.outward;

            return;
        }

        if (above.outward == row_none) return;

        position = above.outward;
    }
}

pub fn strongest(proofs: *const StandingProofs, query: *const Query) u64 {
    assert(proofs.settled);
    assert(query.within <= query.offset);

    const rows = proofs.rows[0..proofs.count];
    var strength: u64 = 0;
    var remaining = std.sort.partitionPoint(Row, rows, query.*, Query.reaches);

    for (0..rows.len) |_| {
        if (remaining == 0) break;

        const row = &rows[remaining - 1];
        if (row.proof.key != query.key) break;
        if (row.proof.stands_from <= query.within) break;
        if (row.proof.stands_until > query.offset) strength = @max(strength, row.proof.strength);

        remaining = if (row.outward == row_none) 0 else row.outward + 1;
    }

    return strength;
}

test "the strongest standing proof is the one a scan over every proof finds" {
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(1892);
    var proofs: StandingProofs = try .init(gpa, Nested.proof_count_max);
    defer proofs.deinit(gpa);

    const nested = try gpa.create(Nested);
    defer gpa.destroy(nested);

    var found_count: u32 = 0;

    for (0..24) |round| {
        const key_count: u32 = @intCast(1 + round % 5);

        nested.fill(random.random(), key_count);
        proofs.clear();

        for (nested.proofs[0..nested.proof_count]) |*proof| proofs.push(proof);

        proofs.settle();

        for (0..Nested.length) |offset| {
            const block = &nested.blocks[random.random().uintLessThan(u32, nested.block_count)];
            const holds = block.start <= offset and offset < block.end;

            const query: Query = .{
                .key = random.random().uintLessThan(u32, key_count),
                .offset = @intCast(offset),
                .within = if (holds) block.start else 0,
            };

            const expected = nested.strongest_scanned(&query);

            if (expected > 0) found_count += 1;

            try std.testing.expectEqual(expected, proofs.strongest(&query));
        }
    }

    try std.testing.expect(found_count > 10_000);
}

const Block = struct {
    end: u32,
    parent: u32,
    start: u32,
};

const Nested = struct {
    block_count: u32,
    blocks: [block_count_max]Block,
    proof_count: u32,
    proofs: [proof_count_max]Proof,

    const block_count_max = 512;
    const length = 4_096;
    const proof_count_max = 2_048;

    fn fill(nested: *Nested, random: std.Random, key_count: u32) void {
        assert(key_count > 0);

        nested.block_count = 1;
        nested.proof_count = 0;
        nested.blocks[0] = .{ .end = length, .parent = 0, .start = 0 };

        var current: u32 = 0;

        for (1..length) |position| {
            const at: u32 = @intCast(position);

            switch (random.uintLessThan(u32, 8)) {
                0 => if (nested.block_count < block_count_max) {
                    nested.blocks[nested.block_count] = .{
                        .end = length,
                        .parent = current,
                        .start = at,
                    };
                    current = nested.block_count;
                    nested.block_count += 1;
                },
                1 => if (current > 0) {
                    nested.blocks[current].end = at;
                    current = nested.blocks[current].parent;
                },
                2, 3, 4 => if (nested.proof_count < proof_count_max) {
                    nested.proofs[nested.proof_count] = .{
                        .key = random.uintLessThan(u32, key_count),
                        .parent = current,
                        .stands_from = at,
                        .stands_until = length,
                        .strength = 1 + random.uintLessThan(u32, 9),
                    };
                    nested.proof_count += 1;
                },
                else => {},
            }
        }

        for (nested.proofs[0..nested.proof_count]) |*proof| {
            proof.stands_until = nested.blocks[proof.parent].end;
        }
    }

    fn strongest_scanned(nested: *const Nested, query: *const Query) u64 {
        assert(query.within <= query.offset);

        var strength: u64 = 0;

        for (nested.proofs[0..nested.proof_count]) |*proof| {
            if (proof.key != query.key) continue;
            if (proof.stands_from <= query.within) continue;
            if (proof.stands_from > query.offset) continue;
            if (proof.stands_until <= query.offset) continue;

            strength = @max(strength, proof.strength);
        }

        return strength;
    }
};

test "a proof stands from the end of its guard to the end of the block around it" {
    const gpa = std.testing.allocator;
    var proofs: StandingProofs = try .init(gpa, 4);
    defer proofs.deinit(gpa);

    const outer: Proof = .{
        .key = 7,
        .parent = 1,
        .stands_from = 10,
        .stands_until = 100,
        .strength = 2,
    };

    var inner = outer;
    inner.parent = 2;
    inner.stands_from = 30;
    inner.stands_until = 40;
    inner.strength = 5;

    proofs.push(&inner);
    proofs.push(&outer);
    proofs.settle();

    for ([_][3]u64{
        .{ 9, 0, 0 },
        .{ 10, 0, 2 },
        .{ 29, 0, 2 },
        .{ 30, 0, 5 },
        .{ 39, 20, 5 },
        .{ 40, 0, 2 },
        .{ 40, 20, 0 },
        .{ 99, 9, 2 },
        .{ 100, 0, 0 },
    }) |row| {
        const query: Query = .{
            .key = 7,
            .offset = @intCast(row[0]),
            .within = @intCast(row[1]),
        };

        try std.testing.expectEqual(row[2], proofs.strongest(&query));
    }

    try std.testing.expectEqual(0, proofs.strongest(&.{ .key = 6, .offset = 50, .within = 0 }));
    try std.testing.expectEqual(0, proofs.strongest(&.{ .key = 8, .offset = 50, .within = 0 }));
}
