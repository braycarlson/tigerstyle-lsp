const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Capacity = scylla.Front.Capacity.Semantic;
const Context = @import("context.zig");
const Language = scylla.Language;
const Reference = scylla.Front.Bindings.Reference;
const StaticAllocator = scylla.StaticAllocator;
const ZigView = scylla.zig.View;

count: u32,
rows: []Write,
state: State,

const BindingWrites = @This();

pub const Write = struct {
    binding: u32,
    node: u32,

    pub fn before_node(node: u32, write: Write) bool {
        assert(write.binding < std.math.maxInt(u32));

        return write.node < node;
    }

    fn less(_: void, left: Write, right: Write) bool {
        assert(left.binding == right.binding);

        return left.node < right.node;
    }

    fn precedes(binding: u32, write: Write) bool {
        assert(write.binding < std.math.maxInt(u32));

        return write.binding < binding;
    }
};

const State = enum {
    built,
    unbuilt,
};

const Written = union(enum) {
    assigned: ZigView,
    changed,
};

const climb_step_max: u32 = 8;

pub fn init(
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!BindingWrites {
    assert(capacity.reference_count_max > 0);

    const rows = try StaticAllocator.reserve(Write, gpa, capacity.reference_count_max);

    assert(rows.len == capacity.reference_count_max);

    return .{ .count = 0, .rows = rows, .state = .unbuilt };
}

pub fn deinit(writes: *BindingWrites, gpa: std.mem.Allocator) void {
    assert(writes.count <= writes.rows.len);

    StaticAllocator.release(Write, gpa, writes.rows);
    writes.* = undefined;
}

pub fn reset(writes: *BindingWrites) void {
    writes.count = 0;
    writes.state = .unbuilt;

    assert(writes.rows.len > 0);
}

pub fn ensure(writes: *BindingWrites, context: *const Context) void {
    assert(is_tracked(context.front.language));

    if (writes.state == .built) return;

    assert(writes.count == 0);

    for (0..context.front.bindings().count()) |position| {
        writes.binding_collect(context, @intCast(position));
    }

    writes.state = .built;
}

pub fn of(writes: *const BindingWrites, binding: u32) []const Write {
    assert(writes.state == .built);
    assert(binding < std.math.maxInt(u32));

    const rows = writes.rows[0..writes.count];
    const first = std.sort.partitionPoint(Write, rows, binding, Write.precedes);
    const end = std.sort.partitionPoint(Write, rows, binding + 1, Write.precedes);

    assert(first <= end);

    return rows[first..end];
}

pub fn zig_assignment_of(named: ZigView) ?ZigView {
    assert(named.index() < named.tree.count());

    const written = zig_written(named) orelse return null;

    return switch (written) {
        .assigned => |assignment| assignment,
        .changed => null,
    };
}

fn binding_collect(writes: *BindingWrites, context: *const Context, binding: u32) void {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());
    assert(writes.state == .unbuilt);

    if (context.front.language == .zig) {
        if (!is_zig_variable(context, binding)) return;
    }

    const first = writes.count;
    var references = bindings.references_of(binding);

    for (0..references.remaining) |_| {
        const reference = references.next() orelse break;
        const node = written_node(context, &reference) orelse continue;

        writes.rows[writes.count] = .{ .binding = binding, .node = node };
        writes.count += 1;
    }

    std.sort.pdq(Write, writes.rows[first..writes.count], {}, Write.less);
}

fn written_node(context: *const Context, reference: *const Reference) ?u32 {
    assert(is_tracked(context.front.language));
    assert(reference.name.end() <= context.source.len);

    if (context.front.language != .zig) return if (reference.is_store) reference.node else null;

    const named = (context.view_at(.name, reference.name.offset) orelse return null).zig;
    if (zig_written(named) == null) return null;

    return named.index();
}

fn is_tracked(language: Language) bool {
    const tracked = switch (language) {
        .javascript, .typescript, .zig => true,
        else => false,
    };

    if (language == .python) assert(!tracked);
    if (language == .zig) assert(tracked);

    return tracked;
}

fn is_zig_variable(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .zig);
    assert(binding < bindings.count());

    const declaration = context.view(bindings.at(binding).node).zig;
    if (declaration.kind() != .var_decl) return false;

    const variable = declaration.as_declaration() orelse return false;

    return variable.is_mutable();
}

fn zig_written(named: ZigView) ?Written {
    assert(named.index() < named.tree.count());

    var current = named;

    for (0..climb_step_max) |_| {
        const parent = current.parent() orelse return null;
        const first = parent.child_first() orelse return null;
        const leads = first.index() == current.index();

        switch (parent.kind()) {
            .address_of => return .changed,
            .array_access, .deref, .field_access, .grouped_expression => {
                if (!leads) return null;

                current = parent;
            },
            .assign,
            .assign_add,
            .assign_add_sat,
            .assign_add_wrap,
            .assign_bit_and,
            .assign_bit_or,
            .assign_bit_xor,
            .assign_div,
            .assign_mod,
            .assign_mul,
            .assign_mul_sat,
            .assign_mul_wrap,
            .assign_shl,
            .assign_shl_sat,
            .assign_shr,
            .assign_sub,
            .assign_sub_sat,
            .assign_sub_wrap,
            => return if (leads) .{ .assigned = parent } else null,
            .assign_destructure => {
                const value = parent.children().last() orelse return null;

                return if (value.index() == current.index()) null else .changed;
            },
            else => return null,
        }
    }

    return null;
}
