const std = @import("std");
const assert = std.debug.assert;

pub const Name = struct {
    text: []const u8,

    pub fn equals(name: *const Name, other: *const Name) bool {
        assert(name.text.len > 0);
        assert(other.text.len > 0);

        return std.mem.eql(u8, name.text, other.text);
    }
};

pub fn RecentType(comptime Key: type, comptime Row: type) type {
    return struct {
        count: u32,
        keys: [row_count_max]Key,
        rows: [row_count_max]Row,
        step: u32,
        steps: [row_count_max]u32,

        const Recent = @This();

        pub const empty: Recent = .{
            .count = 0,
            .keys = undefined,
            .rows = undefined,
            .step = 0,
            .steps = undefined,
        };

        pub fn find(recent: *Recent, key: Key) ?*Row {
            assert(recent.count <= row_count_max);
            assert(recent.step < std.math.maxInt(u32));

            for (recent.keys[0..recent.count], 0..) |held, index| {
                if (!matches(.{ .held = &held, .key = &key })) continue;

                recent.step += 1;
                recent.steps[index] = recent.step;

                return &recent.rows[index];
            }

            return null;
        }

        pub fn insert(recent: *Recent, key: Key, row: Row) *Row {
            assert(recent.count <= row_count_max);
            assert(recent.step < std.math.maxInt(u32));

            const index = recent.vacant();

            recent.step += 1;
            recent.count = @max(recent.count, index + 1);
            recent.keys[index] = key;
            recent.rows[index] = row;
            recent.steps[index] = recent.step;

            return &recent.rows[index];
        }

        fn matches(options: struct { held: *const Key, key: *const Key }) bool {
            const compares_itself = switch (@typeInfo(Key)) {
                .@"struct" => @hasDecl(Key, "equals"),
                else => false,
            };

            return if (compares_itself)
                options.held.equals(options.key)
            else
                std.meta.eql(options.held.*, options.key.*);
        }

        fn vacant(recent: *const Recent) u32 {
            assert(recent.count <= row_count_max);

            if (recent.count < row_count_max) return recent.count;

            const oldest = std.mem.findMin(u32, &recent.steps);

            assert(oldest < row_count_max);

            return @intCast(oldest);
        }
    };
}

const row_count_max: u32 = 64;

test "a new row replaces the one that was read least recently" {
    var recent: RecentType(u32, u32) = .empty;

    try std.testing.expectEqual(null, recent.find(0));

    for (0..row_count_max) |position| {
        const key: u32 = @intCast(position);
        const row = recent.insert(key, key * 2);

        try std.testing.expectEqual(key * 2, row.*);
    }

    recent.find(0).?.* = 7;
    recent.insert(row_count_max, 9).* += 1;

    try std.testing.expectEqual(7, recent.find(0).?.*);
    try std.testing.expectEqual(null, recent.find(1));
    try std.testing.expectEqual(4, recent.find(2).?.*);
    try std.testing.expectEqual(10, recent.find(row_count_max).?.*);
}
