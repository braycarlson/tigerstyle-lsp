const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const StaticAllocator = scylla.StaticAllocator;
const StoreMemo = @import("store_memo.zig");

cursors: []u32,
effects: []Effect,
function_count: u32,
memo: StoreMemo,
path: []u32,
path_count: u32,
returns: []Effect,
rounds: []u32,
states: []State,
walked: []u32,
walked_count: u32,

const FunctionEffects = @This();

pub const Captured = struct {
    binding: u32,
    level: Level,

    fn equals(captured: Captured, other: Captured) bool {
        return captured.binding == other.binding and captured.level == other.level;
    }
};

pub const Effect = struct {
    captured: [captured_count_max]Captured,
    captured_count: u32,
    inner: u32,
    lent: u32,
    outside: bool,
    partial: bool,
    written: u32,

    pub const none: Effect = .{
        .captured = @splat(.{ .binding = 0, .level = .variable }),
        .captured_count = 0,
        .inner = 0,
        .lent = 0,
        .outside = false,
        .partial = false,
        .written = 0,
    };

    pub const parameter_count_max: u32 = 32;

    pub const unknown: Effect = .{
        .captured = none.captured,
        .captured_count = 0,
        .inner = 0,
        .lent = 0,
        .outside = false,
        .partial = true,
        .written = 0,
    };

    pub fn add(effect: *Effect, origin: Origin) void {
        assert(effect.captured_count <= captured_count_max);
        if (origin == .parameter) assert(origin.parameter < parameter_count_max);

        switch (origin) {
            .captured => |held| effect.capture(held),
            .outside => effect.outside = true,
            .own => {},
            .parameter => |ordinal| effect.written |= mask_of(ordinal),
            .unknown => effect.partial = true,
        }
    }

    pub fn add_at(effect: *Effect, origin: Origin, level: Level) void {
        assert(effect.captured_count <= captured_count_max);
        if (origin == .captured) assert(origin.captured.level == level);

        if (level == .inside) effect.add_inside(origin) else effect.add(origin);
    }

    pub fn add_inside(effect: *Effect, origin: Origin) void {
        assert(effect.captured_count <= captured_count_max);
        if (origin == .parameter) assert(origin.parameter < parameter_count_max);

        effect.add(origin);

        if (origin == .parameter) effect.inner |= mask_of(origin.parameter);

        assert(effect.inner & ~effect.written == 0);
    }

    pub fn borrows(effect: *const Effect, ordinal: u32) bool {
        assert(ordinal < parameter_count_max);

        return effect.lent & mask_of(ordinal) != 0;
    }

    pub fn captures(effect: *const Effect) []const Captured {
        assert(effect.captured_count <= captured_count_max);

        return effect.captured[0..effect.captured_count];
    }

    pub fn is_none(effect: *const Effect) bool {
        assert(effect.captured_count <= captured_count_max);

        if (effect.outside) return false;
        if (effect.partial) return false;
        if (effect.captured_count > 0) return false;
        return !effect.marks_a_parameter();
    }

    pub fn lend(effect: *Effect, ordinal: u32) void {
        assert(ordinal < parameter_count_max);

        effect.lent |= mask_of(ordinal);

        assert(effect.borrows(ordinal));
    }

    pub fn marks(effect: *const Effect, ordinal: u32) bool {
        assert(ordinal < parameter_count_max);

        return (effect.lent | effect.written) & mask_of(ordinal) != 0;
    }

    pub fn marks_a_parameter(effect: *const Effect) bool {
        assert(effect.captured_count <= captured_count_max);

        return effect.lent | effect.written != 0;
    }

    pub fn reaches_inside(effect: *const Effect, ordinal: u32) bool {
        assert(ordinal < parameter_count_max);

        return effect.inner & mask_of(ordinal) != 0;
    }

    pub fn reclaim(effect: *Effect, ordinal: u32) void {
        assert(ordinal < parameter_count_max);

        effect.lent &= ~mask_of(ordinal);

        assert(effect.marks(ordinal) == effect.writes(ordinal));
    }

    pub fn writes(effect: *const Effect, ordinal: u32) bool {
        assert(ordinal < parameter_count_max);

        return effect.written & mask_of(ordinal) != 0;
    }

    fn capture(effect: *Effect, held: Captured) void {
        assert(effect.captured_count <= captured_count_max);

        for (effect.captures()) |known| {
            if (known.equals(held)) return;
        }

        if (effect.captured_count == captured_count_max) {
            effect.partial = true;

            return;
        }

        effect.captured[effect.captured_count] = held;
        effect.captured_count += 1;
    }

    fn mask_of(ordinal: u32) u32 {
        assert(ordinal < parameter_count_max);

        const mask = @as(u32, 1) << @intCast(ordinal);

        assert(@popCount(mask) == 1);

        return mask;
    }
};

pub const Level = enum { inside, value, variable };

pub const Origin = union(enum) {
    captured: Captured,
    outside,
    own,
    parameter: u32,
    unknown,

    pub fn from_parameter(ordinal: u32) Origin {
        if (ordinal >= Effect.parameter_count_max) return .unknown;
        return .{ .parameter = ordinal };
    }
};

pub const Visit = struct {
    function: u32,
    round: u32,
};

const Change = struct {
    effect: Effect,
    round: u32,
};

const State = enum {
    absent,
    settled,
    walked,
};

const captured_count_max: u32 = 4;

pub fn init(
    gpa: std.mem.Allocator,
    function_count_max: u32,
) std.mem.Allocator.Error!FunctionEffects {
    assert(function_count_max > 0);

    const cursors = try StaticAllocator.reserve(u32, gpa, function_count_max);
    errdefer StaticAllocator.release(u32, gpa, cursors);

    const effects = try StaticAllocator.reserve(Effect, gpa, function_count_max);
    errdefer StaticAllocator.release(Effect, gpa, effects);

    const path = try StaticAllocator.reserve(u32, gpa, function_count_max);
    errdefer StaticAllocator.release(u32, gpa, path);

    const returns = try StaticAllocator.reserve(Effect, gpa, function_count_max);
    errdefer StaticAllocator.release(Effect, gpa, returns);

    const rounds = try StaticAllocator.reserve(u32, gpa, function_count_max);
    errdefer StaticAllocator.release(u32, gpa, rounds);

    const states = try StaticAllocator.reserve(State, gpa, function_count_max);
    errdefer StaticAllocator.release(State, gpa, states);

    const walked = try StaticAllocator.reserve(u32, gpa, function_count_max);

    assert(walked.len == function_count_max);

    return .{
        .cursors = cursors,
        .effects = effects,
        .function_count = 0,
        .memo = .empty,
        .path = path,
        .path_count = 0,
        .returns = returns,
        .rounds = rounds,
        .states = states,
        .walked = walked,
        .walked_count = 0,
    };
}

pub fn deinit(table: *FunctionEffects, gpa: std.mem.Allocator) void {
    assert(table.path_count == 0);
    assert(table.walked_count == 0);

    StaticAllocator.release(u32, gpa, table.walked);
    StaticAllocator.release(State, gpa, table.states);
    StaticAllocator.release(u32, gpa, table.rounds);
    StaticAllocator.release(Effect, gpa, table.returns);
    StaticAllocator.release(u32, gpa, table.path);
    StaticAllocator.release(Effect, gpa, table.effects);
    StaticAllocator.release(u32, gpa, table.cursors);
    table.* = undefined;
}

pub fn begin(table: *FunctionEffects, function_count: u32) void {
    assert(function_count > 0);
    assert(function_count <= table.states.len);

    if (table.function_count == 0) {
        @memset(table.states[0..function_count], .absent);

        table.function_count = function_count;
    }

    assert(table.function_count == function_count);
    assert(table.walked_count == 0);
}

pub fn changed_since(table: *const FunctionEffects, visit: Visit) bool {
    assert(table.states[visit.function] != .absent);
    assert(visit.round > 0);

    if (table.effects[visit.function].is_none()) return false;
    if (table.states[visit.function] == .settled) return visit.round == 1;
    return table.rounds[visit.function] + 1 >= visit.round;
}

pub fn effect_at(table: *const FunctionEffects, function: u32) Effect {
    assert(function < table.function_count);
    assert(table.states[function] != .absent);

    return table.effects[function];
}

pub fn enter(table: *FunctionEffects, function: u32) void {
    assert(function < table.function_count);

    if (table.states[function] != .absent) return;

    assert(table.path_count < table.function_count);

    table.cursors[function] = 0;
    table.returns[function] = .none;
    table.states[function] = .walked;
    table.path[table.path_count] = function;
    table.path_count += 1;
}

pub fn finish(table: *FunctionEffects, options: struct { is_settled: bool }) void {
    assert(table.path_count == 0);
    assert(table.walked_count > 0);

    for (table.walked[0..table.walked_count]) |function| {
        assert(table.states[function] == .walked);

        if (!options.is_settled) table.effects[function].partial = true;

        table.states[function] = .settled;
    }

    table.walked_count = 0;
}

pub fn is_settled(table: *const FunctionEffects, function: u32) bool {
    assert(function < table.function_count);

    return table.states[function] == .settled;
}

pub fn leave(table: *FunctionEffects) void {
    assert(table.path_count > 0);
    assert(table.walked_count < table.function_count);

    table.path_count -= 1;
    table.walked[table.walked_count] = table.path[table.path_count];
    table.walked_count += 1;
}

pub fn record(table: *FunctionEffects, function: u32, change: *const Change) void {
    assert(function < table.function_count);
    assert(table.states[function] == .walked);

    table.effects[function] = change.effect;
    table.rounds[function] = change.round;
}

pub fn record_return(table: *FunctionEffects, function: u32, change: *const Change) void {
    assert(function < table.function_count);
    assert(table.states[function] == .walked);

    table.returns[function] = change.effect;
    table.rounds[function] = change.round;
}

pub fn reset(table: *FunctionEffects) void {
    assert(table.path_count == 0);
    assert(table.walked_count == 0);

    table.function_count = 0;
    table.memo = .empty;
}

pub fn return_at(table: *const FunctionEffects, function: u32) Effect {
    assert(function < table.function_count);
    assert(table.states[function] != .absent);

    return table.returns[function];
}

pub fn returns_since(table: *const FunctionEffects, visit: Visit) bool {
    assert(table.states[visit.function] != .absent);
    assert(visit.round > 0);

    if (table.states[visit.function] == .settled) return false;
    if (table.returns[visit.function].is_none()) return false;
    return table.rounds[visit.function] + 1 >= visit.round;
}

pub fn step(table: *FunctionEffects, edge_count: u32) ?u32 {
    const function = table.top() orelse return null;
    const cursor = table.cursors[function];

    assert(cursor <= edge_count);

    if (cursor == edge_count) return null;

    table.cursors[function] = cursor + 1;

    return cursor;
}

pub fn top(table: *const FunctionEffects) ?u32 {
    assert(table.path_count <= table.function_count);

    if (table.path_count == 0) return null;

    const function = table.path[table.path_count - 1];

    assert(table.states[function] == .walked);

    return function;
}

pub fn walked_slice(table: *const FunctionEffects) []const u32 {
    assert(table.walked_count <= table.function_count);

    return table.walked[0..table.walked_count];
}
