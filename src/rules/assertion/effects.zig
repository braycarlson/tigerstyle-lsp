const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_effects = @import("rust_effects.zig");
const rust_writers = @import("rust_writers.zig");
const source_calls = @import("source_calls.zig");
const source_origins = @import("source_origins.zig");
const source_returns = @import("source_returns.zig");
const source_writers = @import("source_writers.zig");
const Context = @import("../context.zig");
const Edge = scylla.Calls.Edge;
const Effect = FunctionEffects.Effect;
const Function = scylla.Calls.Function;
const FunctionEffects = @import("../function_effects.zig");
const Span = scylla.Span;
const View = scylla.View;

pub const Body = struct {
    context: *const Context,
    function: View.Function,
    is_a_method: bool,
    resolved: Resolved,
    row: *const Function,

    pub fn of(context: *const Context, function: *const Function) ?Body {
        assert(function.node < context.front.node_count());

        const held = held_by(context.view(function.node)).as_function() orelse return null;

        return .{
            .context = context,
            .function = held,
            .is_a_method = source_calls.binds_a_receiver(context, function),
            .resolved = .of(context, function),
            .row = function,
        };
    }

    fn held_by(declaration: View) View {
        assert(declaration.index() < declaration.node_count());

        const procedure = switch (declaration) {
            .odin => |held| held.child_first_of(.procedure),
            .go, .javascript, .python, .rust, .zig => null,
        };

        return .{ .odin = procedure orelse return declaration };
    }
};

pub const Namesakes = struct {
    context: *const Context,
    name: []const u8,
    position: u32,

    pub fn next(namesakes: *Namesakes) ?*const Function {
        const context = namesakes.context;
        const rows = context.tables.names.const_slice();

        assert(namesakes.position <= rows.len);

        if (namesakes.position == rows.len) return null;

        const function = &context.tables.functions()[rows[namesakes.position]];
        if (!std.mem.eql(u8, context.span_text(function.name), namesakes.name)) return null;

        namesakes.position += 1;

        return function;
    }

    pub fn of(context: *const Context, name: []const u8) Namesakes {
        assert(name.len > 0);
        assert(context.source.len > 0);

        const first = context.tables.names_start(&.{ .first = name, .second = context.source });

        return .{ .context = context, .name = name, .position = first };
    }
};

const NodeBound = struct {
    call: Span,
    context: *const Context,

    fn precedes(bound: NodeBound, position: u32) bool {
        assert(position < bound.context.front.node_count());

        const span = bound.context.view(position).span();
        if (span.offset != bound.call.offset) return span.offset < bound.call.offset;
        return span.end() > bound.call.end();
    }
};

pub const Resolved = struct {
    edges: []const Edge,

    pub fn holds(resolved: Resolved, call: Span) bool {
        assert(call.length > 0);
        assert(resolved.edges.len <= std.math.maxInt(u32));

        for (resolved.edges[resolved.index_from(call.offset)..]) |edge| {
            if (edge.call.offset != call.offset) return false;
            if (edge.call.length == call.length) return true;
        }

        return false;
    }

    pub fn of(context: *const Context, function: *const Function) Resolved {
        const edges = context.tables.edges.const_slice();

        assert(function.node < context.front.node_count());
        assert(function.edge_start + function.edge_count <= edges.len);

        return .{ .edges = edges[function.edge_start..][0..function.edge_count] };
    }

    pub fn target_only(resolved: Resolved, call: Span) ?u32 {
        assert(call.length > 0);
        assert(resolved.edges.len <= std.math.maxInt(u32));

        var target: ?u32 = null;

        for (resolved.edges[resolved.index_from(call.offset)..]) |edge| {
            if (edge.call.offset != call.offset) break;
            if (edge.call.length != call.length) continue;

            if (target) |known| {
                if (known != edge.target) return null;
            }

            target = edge.target;
        }

        return target;
    }

    fn index_from(resolved: Resolved, offset: u32) u32 {
        assert(resolved.edges.len <= std.math.maxInt(u32));

        const first = std.sort.partitionPoint(Edge, resolved.edges, offset, starts_before);

        assert(first <= resolved.edges.len);

        return @intCast(first);
    }

    fn starts_before(offset: u32, edge: Edge) bool {
        return edge.call.offset < offset;
    }
};

pub const Spreading = struct {
    called: Effect,
    edge: Edge,
};

pub const binding_receiver: u32 = std.math.maxInt(u32);
const round_count_max: u32 = 64;

pub fn call_at(context: *const Context, call: Span) ?View {
    assert(call.length > 0);
    assert(call.end() <= context.source.len);

    if (!context.enclosures.calls_ordered) return null;

    const calls = context.front.nodes_of(.call);
    const bound: NodeBound = .{ .call = call, .context = context };
    const first = std.sort.partitionPoint(u32, calls, bound, NodeBound.precedes);
    if (first == calls.len) return null;

    const held = context.view(calls[first]);
    if (held.span().offset != call.offset) return null;
    if (held.span().end() != call.end()) return null;
    return held;
}

pub fn effect_of(context: *const Context, function: *const Function) Effect {
    const functions = context.tables.functions();
    const table = context.function_effects.?;
    const offset = @intFromPtr(function) - @intFromPtr(functions.ptr);
    const row: u32 = @intCast(@divExact(offset, @sizeOf(Function)));

    assert(context.front.language != .zig);
    assert(&functions[row] == function);

    table.begin(@intCast(functions.len));

    if (!table.is_settled(row)) {
        collect(context, table, row);
        settle(context, table);
    }

    assert(table.is_settled(row));

    return table.effect_at(row);
}

fn calls_a_change(
    context: *const Context,
    table: *const FunctionEffects,
    function: *const Function,
    round: u32,
) bool {
    assert(round > 0);
    assert(function.node < context.front.node_count());

    return for (context.tables.edges_of(function)) |edge| {
        if (table.returns_since(.{ .function = edge.target, .round = round })) break true;
    } else false;
}

fn collect(context: *const Context, table: *FunctionEffects, first: u32) void {
    const edges = context.tables.edges.const_slice();
    const functions = context.tables.functions();

    assert(first < functions.len);
    assert(table.top() == null);

    table.enter(first);

    for (0..functions.len + edges.len) |_| {
        const function = &functions[table.top() orelse break];

        if (table.step(function.edge_count)) |cursor| {
            table.enter(edges[function.edge_start + cursor].target);
        } else {
            table.leave();
        }
    }

    assert(table.top() == null);
}

fn effect_in(context: *const Context, function: *const Function) Effect {
    assert(context.front.language != .zig);
    assert(function.node < context.front.node_count());

    return switch (context.front.language) {
        .rust => rust_writers.effect_in(context, function),
        else => source_writers.effect_in(context, function),
    };
}

fn returns_spread(context: *const Context, table: *FunctionEffects, round: u32) bool {
    const functions = context.tables.functions();
    var changed = false;

    assert(functions.len > 0);
    assert(round < round_count_max);

    for (table.walked_slice()) |row| {
        const function = &functions[row];
        const is_kept = round > 0 and !calls_a_change(context, table, function, round);
        if (is_kept) continue;

        const before = table.return_at(row);
        const returned = source_returns.returned_by(context, function);
        if (std.meta.eql(returned, before)) continue;

        table.record_return(row, &.{ .effect = returned, .round = round });
        changed = true;
    }

    return changed;
}

fn settle(context: *const Context, table: *FunctionEffects) void {
    const functions = context.tables.functions();

    assert(functions.len > 0);
    assert(table.walked_slice().len > 0);

    if (source_origins.holds_references(context)) settle_returns(context, table);

    for (table.walked_slice()) |row| {
        table.record(row, &.{ .effect = effect_in(context, &functions[row]), .round = 0 });
    }

    const is_settled = for (1..round_count_max) |round| {
        if (!spreads(context, table, @intCast(round))) break true;
    } else false;

    table.finish(.{ .is_settled = is_settled });
}

fn settle_returns(context: *const Context, table: *FunctionEffects) void {
    assert(table.walked_slice().len > 0);
    assert(source_origins.holds_references(context));

    for (0..round_count_max) |round| {
        if (!returns_spread(context, table, @intCast(round))) return;
    }

    for (table.walked_slice()) |row| {
        table.record_return(row, &.{ .effect = .unknown, .round = round_count_max });
    }
}

fn spreads(context: *const Context, table: *FunctionEffects, round: u32) bool {
    const functions = context.tables.functions();
    var changed = false;

    assert(round > 0);
    assert(round < round_count_max);

    for (table.walked_slice()) |row| {
        const function = &functions[row];
        if (function.edge_count == 0) continue;

        const body = Body.of(context, function) orelse continue;
        const before = table.effect_at(row);
        var effect = before;

        for (context.tables.edges_of(function)) |edge| {
            if (!table.changed_since(.{ .function = edge.target, .round = round })) continue;

            const spreading: Spreading = .{ .called = table.effect_at(edge.target), .edge = edge };

            switch (context.front.language) {
                .rust => rust_effects.spread_an_edge(&body, &spreading, &effect),
                else => source_calls.spread_an_edge(&body, &spreading, &effect),
            }
        }

        if (std.meta.eql(effect, before)) continue;

        table.record(row, &.{ .effect = effect, .round = round });
        changed = true;
    }

    return changed;
}
