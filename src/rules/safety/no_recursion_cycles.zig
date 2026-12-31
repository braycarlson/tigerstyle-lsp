const std = @import("std");
const assert = std.debug.assert;
const no_recursion = @import("no_recursion.zig");
const Context = @import("../context.zig");
const EdgeTables = no_recursion.EdgeTables;
const ExtraGraph = no_recursion.ExtraGraph;

context: *const Context,
cursors: [node_count_max]u32 = undefined,
extra: *ExtraGraph,
extra_first: [node_count_max]u16 = @splat(absent),
extra_next: [no_recursion.extra_edge_count_max]u16 = undefined,
indexes: [node_count_max]u16 = @splat(absent),
lows: [node_count_max]u16 = undefined,
members: Stack = .{},
path: Stack = .{},
resident: std.StaticBitSet(node_count_max) = .empty,
tables: EdgeTables,
visit_count: u16 = 0,

const Cycles = @This();

const Stack = struct {
    count: u32 = 0,
    held: [node_count_max]u16 = undefined,

    fn last(stack: *const Stack) ?u16 {
        assert(stack.count <= node_count_max);

        if (stack.count == 0) return null;
        return stack.held[stack.count - 1];
    }

    fn pop(stack: *Stack) u16 {
        assert(stack.count > 0);
        assert(stack.count <= node_count_max);

        stack.count -= 1;

        return stack.held[stack.count];
    }

    fn push(stack: *Stack, node: u16) void {
        assert(node < node_count_max);
        assert(stack.count < node_count_max);

        stack.held[stack.count] = node;
        stack.count += 1;
    }
};

const absent = std.math.maxInt(u16);
const node_count_max = no_recursion.cycle_node_count_max;

pub fn mark(context: *const Context, extra: *ExtraGraph, tables: EdgeTables) void {
    const functions = context.tables.functions();
    const count: u32 = @intCast(@min(functions.len, node_count_max));
    var cycles: Cycles = .{ .context = context, .extra = extra, .tables = tables };

    assert(functions.len <= std.math.maxInt(u32));

    for (extra.slice(), 0..) |edge, position| {
        cycles.extra_next[position] = cycles.extra_first[edge.source];
        cycles.extra_first[edge.source] = @intCast(position);
    }

    for (0..count) |node| {
        if (cycles.indexes[node] == absent) cycles.walk(@intCast(node));
    }

    assert(cycles.members.count == 0);
    assert(cycles.visit_count == count);
}

fn enter(cycles: *Cycles, node: u16) void {
    assert(cycles.indexes[node] == absent);
    assert(!cycles.resident.isSet(node));

    cycles.cursors[node] = 0;
    cycles.indexes[node] = cycles.visit_count;
    cycles.lows[node] = cycles.visit_count;
    cycles.members.push(node);
    cycles.path.push(node);
    cycles.resident.set(node);
    cycles.visit_count += 1;
}

fn leave(cycles: *Cycles, node: u16) void {
    const left = cycles.path.pop();

    assert(left == node);
    assert(cycles.resident.isSet(node));

    if (cycles.path.last()) |above| {
        cycles.lows[above] = @min(cycles.lows[above], cycles.lows[node]);
    }

    if (cycles.lows[node] != cycles.indexes[node]) return;

    const is_cycle = cycles.members.last() != node;

    for (0..cycles.members.count) |_| {
        const member = cycles.members.pop();

        cycles.resident.unset(member);

        if (is_cycle) cycles.extra.mark(member);
        if (member == node) return;
    }

    unreachable;
}

fn target_next(cycles: *Cycles, node: u16) ?u16 {
    assert(cycles.resident.isSet(node));

    const context = cycles.context;
    const function = &context.tables.functions()[node];
    const edges = context.tables.edges.const_slice()[function.edge_start..][0..function.edge_count];

    assert(cycles.cursors[node] <= edges.len);

    for (edges[cycles.cursors[node]..]) |edge| {
        assert(edge.source == node);

        cycles.cursors[node] += 1;

        const target = edge.target;
        if (target >= node_count_max) continue;
        if (!no_recursion.base_edge_valid(context, cycles.tables, edge)) continue;

        assert(target < context.tables.functions().len);

        return @intCast(target);
    }

    const position = cycles.extra_first[node];
    if (position == absent) return null;

    cycles.extra_first[node] = cycles.extra_next[position];

    const target = cycles.extra.edges[position].target;

    assert(target < node_count_max);

    return @intCast(target);
}

fn visit(cycles: *Cycles, options: struct { node: u16, target: u16 }) void {
    assert(cycles.resident.isSet(options.node));
    assert(options.target < node_count_max);

    if (options.target == options.node) return cycles.extra.mark(options.node);
    if (cycles.indexes[options.target] == absent) return cycles.enter(options.target);

    if (cycles.resident.isSet(options.target)) {
        cycles.lows[options.node] = @min(cycles.lows[options.node], cycles.indexes[options.target]);
    }
}

fn walk(cycles: *Cycles, root: u16) void {
    const edge_count = cycles.context.tables.edges.const_slice().len + cycles.extra.edge_count;
    const step_count_max = edge_count + node_count_max;

    assert(cycles.path.count == 0);
    assert(root < node_count_max);

    cycles.enter(root);

    for (0..step_count_max) |_| {
        const node = cycles.path.last() orelse return;

        if (cycles.target_next(node)) |target| {
            cycles.visit(.{ .node = node, .target = target });
        } else {
            cycles.leave(node);
        }
    }

    assert(cycles.path.count == 0);
}
