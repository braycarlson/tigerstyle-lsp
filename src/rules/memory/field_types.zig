const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const language_rule = @import("no_dynamic_alloc_languages.zig");
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const Context = @import("../context.zig");
const Front = scylla.Front;
const StaticAllocator = scylla.StaticAllocator;

front: ?*const Front,
rows: []Row,

const FieldTypes = @This();

pub const Row = struct {
    all_allocators: bool = true,
    all_fixed_buffers: bool = true,
    has_a_field: bool = false,
    is_read: bool = false,
};

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!FieldTypes {
    assert(node_count_max > 0);

    const rows = try StaticAllocator.reserve(Row, gpa, node_count_max);

    assert(rows.len == node_count_max);

    return .{ .front = null, .rows = rows };
}

pub fn deinit(types: *FieldTypes, gpa: std.mem.Allocator) void {
    assert(types.rows.len > 0);

    StaticAllocator.release(Row, gpa, types.rows);
    types.* = undefined;
}

pub fn reset(types: *FieldTypes) void {
    types.front = null;

    assert(types.rows.len > 0);
}

pub fn of(types: *FieldTypes, context: *const Context, name: []const u8) Row {
    assert(context.front.language == .zig);
    assert(name.len > 0);

    types.ensure(context.front);

    var fields = context.nodes().nodes_of(&.{ .category = .declaration, .name = name });
    const opening = fields.next() orelse return .{};
    const held = &types.rows[opening.index()];

    if (!held.is_read) held.* = read(context, name);

    assert(held.is_read);

    return held.*;
}

fn ensure(types: *FieldTypes, front: *const Front) void {
    assert(front.node_count() <= types.rows.len);

    if (types.front) |held| {
        assert(held == front);

        return;
    }

    @memset(types.rows[0..front.node_count()], .{});
    types.front = front;
}

fn read(context: *const Context, name: []const u8) Row {
    assert(name.len > 0);

    var fields = context.nodes().nodes_of(&.{ .category = .declaration, .name = name });
    var row: Row = .{ .is_read = true };

    for (0..context.front.node_count()) |_| {
        const view = fields.next() orelse break;
        const field = view.as_field() orelse continue;

        row.has_a_field = true;

        if (field.type_of()) |typed| {
            row.all_allocators = row.all_allocators and
                language_rule.zig_is_allocator_type(context, typed);

            row.all_fixed_buffers = row.all_fixed_buffers and
                no_dynamic_alloc.is_fixed_buffer_type(context, typed);
        } else {
            row.all_allocators = false;
            row.all_fixed_buffers = false;
        }

        const is_settled = !row.all_allocators and !row.all_fixed_buffers;

        if (is_settled) break;
    }

    if (row.has_a_field) return row;

    assert(row.all_allocators);
    assert(row.all_fixed_buffers);

    return row;
}
