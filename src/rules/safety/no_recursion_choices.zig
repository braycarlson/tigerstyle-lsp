const std = @import("std");
const assert = std.debug.assert;
const no_recursion = @import("no_recursion.zig");
const Context = @import("../context.zig");
const ExtraGraph = no_recursion.ExtraGraph;

choice_count: u32 = 0,
choices: [choice_count_max]Choice = undefined,
target_count: u32 = 0,
targets: [target_count_max]u16 = undefined,

const Choices = @This();
const Choice = struct { count: u16, first: u16, source: u16 };

const Closure = struct {
    count: u32,
    functions: [node_count_max]u16,
    positions: [no_recursion.cycle_node_count_max]u16,
    reached: [node_count_max]Nodes,
    successors: [node_count_max]Nodes,

    fn add(closure: *Closure, function: u32) bool {
        assert(closure.count <= node_count_max);

        if (function >= no_recursion.cycle_node_count_max) return false;
        if (closure.positions[function] != absent) return true;
        if (closure.count == node_count_max) return false;

        closure.functions[closure.count] = @intCast(function);
        closure.positions[function] = @intCast(closure.count);
        closure.reached[closure.count] = .empty;
        closure.successors[closure.count] = .empty;
        closure.count += 1;

        return true;
    }

    fn advance(closure: *Closure, choices: *const Choices) bool {
        assert(closure.count <= node_count_max);
        assert(choices.choice_count > 0);

        var has_grown = false;

        for (choices.choices[0..choices.choice_count]) |*choice| {
            const shared = closure.shared_by(choices, choice);
            const source = closure.positions[choice.source];

            if (closure.grow(source, &shared)) has_grown = true;
        }

        for (0..closure.count) |distance| {
            const source = closure.count - distance - 1;
            var targets = closure.successors[source].iterator(.{ .kind = .set });

            for (0..closure.count) |_| {
                const target = targets.next() orelse break;
                const nodes = closure.beyond(target);

                if (closure.grow(source, &nodes)) has_grown = true;
            }
        }

        return has_grown;
    }

    fn beyond(closure: *const Closure, position: usize) Nodes {
        assert(position < closure.count);

        var nodes = closure.reached[position];

        nodes.set(position);

        assert(nodes.isSet(position));

        return nodes;
    }

    fn connect(closure: *Closure, context: *const Context, extra: *const ExtraGraph) bool {
        const functions = context.tables.functions();

        assert(closure.count > 0);
        assert(functions.len > 0);

        for (0..node_count_max) |cursor| {
            if (cursor == closure.count) return true;

            const function = closure.functions[cursor];

            for (context.tables.edges_of(&functions[function])) |edge| {
                if (!closure.link(cursor, edge.target)) return false;
            }

            for (extra.slice()) |edge| {
                if (edge.source != function) continue;
                if (!closure.link(cursor, edge.target)) return false;
            }
        }

        return closure.count == node_count_max;
    }

    fn grow(closure: *Closure, position: usize, nodes: *const Nodes) bool {
        assert(position < closure.count);

        const held = closure.reached[position];
        const grown = held.unionWith(nodes.*);

        closure.reached[position] = grown;

        return !grown.eql(held);
    }

    fn link(closure: *Closure, source: usize, target: u32) bool {
        assert(source < closure.count);

        if (!closure.add(target)) return false;

        closure.successors[source].set(closure.positions[target]);

        return true;
    }

    fn shared_by(closure: *const Closure, choices: *const Choices, choice: *const Choice) Nodes {
        assert(choice.count > 0);
        assert(choice.first + choice.count <= choices.target_count);

        var shared: Nodes = .full;

        for (choices.targets[choice.first..][0..choice.count]) |target| {
            shared.setIntersection(closure.beyond(closure.positions[target]));
        }

        return shared;
    }
};

const Nodes = std.StaticBitSet(node_count_max);
const absent = std.math.maxInt(u16);
const choice_count_max: u32 = 512;
const node_count_max: u32 = 512;
const round_count_max: u32 = 64;
const target_count_max: u32 = 4_096;

pub fn mark(choices: *const Choices, context: *const Context, extra: *ExtraGraph) void {
    assert(choices.choice_count <= choice_count_max);
    assert(choices.target_count <= target_count_max);

    if (choices.choice_count == 0) return;

    var closure: Closure = undefined;

    closure.count = 0;
    closure.positions = @splat(absent);

    for (choices.choices[0..choices.choice_count]) |*choice| {
        if (!closure.add(choice.source)) return;

        for (choices.targets[choice.first..][0..choice.count]) |target| {
            if (!closure.add(target)) return;
        }
    }

    if (!closure.connect(context, extra)) return;

    for (0..round_count_max) |_| {
        if (!closure.advance(choices)) break;
    }

    for (closure.functions[0..closure.count], 0..) |function, position| {
        if (closure.reached[position].isSet(position)) extra.mark(function);
    }
}

pub fn push(choices: *Choices, source: u32, targets: []const u32) void {
    assert(targets.len > 1);
    assert(choices.target_count <= target_count_max);

    if (choices.choice_count == choice_count_max) return;
    if (choices.target_count + targets.len > target_count_max) return;
    if (source >= no_recursion.cycle_node_count_max) return;

    const first = choices.target_count;

    for (targets, first..) |target, index| {
        if (target >= no_recursion.cycle_node_count_max) return;

        choices.targets[index] = @intCast(target);
    }

    choices.choices[choices.choice_count] = .{
        .count = @intCast(targets.len),
        .first = @intCast(first),
        .source = @intCast(source),
    };

    choices.choice_count += 1;
    choices.target_count += @intCast(targets.len);
}
