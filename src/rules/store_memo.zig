const std = @import("std");
const assert = std.debug.assert;
const RecentType = @import("recent.zig").RecentType;

fillings: RecentType(FillingsKey, Fillings),
members: RecentType(MemberKey, MemberStore),
names: RecentType(u32, NameStores),

const StoreMemo = @This();

pub const Fillings = struct {
    first: u32,
    replaced: u32,
    second: u32,
    until: u32,

    pub const none: Fillings = .{
        .first = offset_none,
        .replaced = offset_none,
        .second = offset_none,
        .until = offset_none,
    };

    pub fn add(fillings: *Fillings, offset: u32) void {
        assert(offset < offset_none);
        assert(fillings.first <= fillings.second);

        const later = @max(fillings.first, offset);

        fillings.first = @min(fillings.first, offset);
        fillings.second = @min(fillings.second, later);
    }

    pub fn other_than(fillings: *const Fillings, offset: u32) u32 {
        assert(offset < offset_none);
        assert(fillings.first <= fillings.second);

        const first = if (fillings.first == offset) fillings.second else fillings.first;

        return @min(first, fillings.until);
    }
};

pub const FillingsKey = struct {
    binding: u32,
    is_deep: bool,
    member: []const u8,

    pub fn equals(key: *const FillingsKey, other: *const FillingsKey) bool {
        if (key.binding != other.binding) return false;
        if (key.is_deep != other.is_deep) return false;
        return std.mem.eql(u8, key.member, other.member);
    }
};

pub const Interval = struct {
    after: u32,
    before: u32,
};

pub const MemberKey = struct {
    function: u32,
    member: u32,
};

pub const MemberStore = union(enum) {
    absent,
    found: u32,
    settled: u32,
    unknown,
};

pub const NameStore = struct {
    node: u32,
    offset: u32,
};

pub const NameStores = struct {
    count: u32,
    is_short: bool,
    rows: [name_store_count_max]NameStore,
    until: u32,

    pub const none: NameStores = .{
        .count = 0,
        .is_short = false,
        .rows = @splat(.{ .node = 0, .offset = 0 }),
        .until = offset_none,
    };

    pub fn add(stores: *NameStores, store: NameStore) void {
        assert(store.offset < offset_none);
        assert(stores.count <= name_store_count_max);

        if (stores.count == name_store_count_max) {
            stores.is_short = true;

            return;
        }

        stores.rows[stores.count] = store;
        stores.count += 1;
    }

    pub fn slice(stores: *const NameStores) []const NameStore {
        assert(stores.count <= name_store_count_max);

        return stores.rows[0..stores.count];
    }

    pub fn stores_within(stores: *const NameStores, interval: Interval) bool {
        assert(interval.after <= interval.before);
        assert(interval.before < offset_none);

        if (stores.is_short) return true;
        if (stores.until < interval.before) return true;

        return for (stores.slice()) |store| {
            if (store.offset <= interval.after) continue;
            if (store.offset < interval.before) break true;
        } else false;
    }
};

pub const empty: StoreMemo = .{ .fillings = .empty, .members = .empty, .names = .empty };
const name_store_count_max: u32 = 8;
const offset_none: u32 = std.math.maxInt(u32);

test "the fillings of a name keep the two lowest offsets in any order" {
    const orders = [_][3]u32{ .{ 3, 5, 9 }, .{ 9, 3, 5 }, .{ 5, 9, 3 } };

    for (orders) |order| {
        var fillings: Fillings = .none;

        for (order) |offset| fillings.add(offset);

        try std.testing.expectEqual(3, fillings.other_than(4));
        try std.testing.expectEqual(5, fillings.other_than(3));

        fillings.until = 2;

        try std.testing.expectEqual(2, fillings.other_than(4));
    }
}

test "a store counts between two offsets until the row is short" {
    var stores: NameStores = .none;

    try std.testing.expect(!stores.stores_within(.{ .after = 0, .before = 90 }));

    for (1..name_store_count_max + 1) |position| {
        const offset: u32 = @intCast(position * 10);

        stores.add(.{ .node = 0, .offset = offset });

        const around: Interval = .{ .after = offset - 1, .before = offset + 1 };
        const beyond: Interval = .{ .after = offset, .before = offset + 9 };

        try std.testing.expect(stores.stores_within(around));
        try std.testing.expect(!stores.stores_within(beyond));
    }

    try std.testing.expect(!stores.is_short);

    stores.add(.{ .node = 0, .offset = 90 });

    try std.testing.expect(stores.stores_within(.{ .after = 80, .before = 89 }));
    try std.testing.expectEqual(name_store_count_max, stores.slice().len);
}

test "a name that was not read to its end may be stored later" {
    var stores: NameStores = .none;

    stores.until = 40;

    try std.testing.expect(!stores.stores_within(.{ .after = 10, .before = 40 }));
    try std.testing.expect(stores.stores_within(.{ .after = 10, .before = 41 }));
}
