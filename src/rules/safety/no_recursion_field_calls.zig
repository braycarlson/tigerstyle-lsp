const std = @import("std");
const assert = std.debug.assert;

pub const FieldCalls = struct {
    count: u32 = 0,
    rows: []Row,
    state: State = .absent,

    pub const Field = struct {
        name: []const u8,
        owner: Owner,

        fn hash(field: *const Field) u32 {
            assert(field.name.len > 0);

            const named = std.hash.Fnv1a_32.hash(field.name);

            return switch (field.owner) {
                .any => named,
                .container => |node| std.hash.int(named +% std.hash.int(node)),
                .type_name => |text| std.hash.int(named ^ std.hash.Fnv1a_32.hash(text)),
            };
        }
    };

    pub const Owner = union(enum) {
        any,
        container: u32,
        type_name: []const u8,
    };

    pub const Row = struct {
        hash: u32,
        node: u32,

        fn less(_: void, left: Row, right: Row) bool {
            if (left.hash != right.hash) return left.hash < right.hash;
            return left.node < right.node;
        }

        fn follows(hash: u32, row: Row) bool {
            assert(row.node < std.math.maxInt(u32));

            return row.hash <= hash;
        }

        fn precedes(hash: u32, row: Row) bool {
            assert(row.node < std.math.maxInt(u32));

            return row.hash < hash;
        }
    };

    const State = enum {
        absent,
        overflowed,
        sorted,
    };

    pub fn finish(fields: *FieldCalls) void {
        assert(fields.count <= fields.rows.len);
        assert(fields.state != .sorted);

        if (fields.state == .overflowed) return;

        std.sort.pdq(Row, fields.rows[0..fields.count], {}, Row.less);
        fields.state = .sorted;
    }

    pub fn holds(fields: *const FieldCalls, name: []const u8) bool {
        assert(fields.state != .absent);
        assert(name.len > 0);

        if (fields.state == .overflowed) return true;

        return fields.of(&.{ .name = name, .owner = .any }).len > 0;
    }

    pub fn of(fields: *const FieldCalls, field: *const Field) []const Row {
        assert(field.name.len > 0);
        assert(fields.state == .sorted);
        assert(fields.count <= fields.rows.len);

        const hash = field.hash();
        const rows = fields.rows[0..fields.count];
        const first = std.sort.partitionPoint(Row, rows, hash, Row.precedes);
        const end = std.sort.partitionPoint(Row, rows, hash, Row.follows);

        assert(first <= end);

        return rows[first..end];
    }

    pub fn push(fields: *FieldCalls, field: *const Field, node: u32) void {
        assert(field.name.len > 0);
        assert(fields.state != .sorted);
        assert(node < std.math.maxInt(u32));

        if (fields.count == fields.rows.len) {
            fields.state = .overflowed;
            return;
        }

        fields.rows[fields.count] = .{ .hash = field.hash(), .node = node };
        fields.count += 1;
    }
};

pub const row_count_max: u32 = 8_192;
