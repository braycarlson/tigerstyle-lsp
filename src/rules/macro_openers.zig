const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Conventions = @import("../linter.zig").Conventions;
const StaticAllocator = scylla.StaticAllocator;
const Token = scylla.Token;

count: u32,
indexes: []u32,
overflowed: bool,

const MacroOpeners = @This();
const Stretch = struct { ceiling: u32, floor: u32 };
const opener_count_max: u32 = 1 << 16;

pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!MacroOpeners {
    const indexes = try StaticAllocator.reserve(u32, gpa, opener_count_max);

    assert(indexes.len == opener_count_max);

    return .{ .count = 0, .indexes = indexes, .overflowed = false };
}

pub fn deinit(openers: *MacroOpeners, gpa: std.mem.Allocator) void {
    assert(openers.count <= openers.indexes.len);

    StaticAllocator.release(u32, gpa, openers.indexes);
    openers.* = undefined;
}

pub fn build(openers: *MacroOpeners, tokens: []const Token, conventions: *const Conventions) void {
    assert(tokens.len <= std.math.maxInt(u32));

    openers.count = 0;
    openers.overflowed = false;

    if (!conventions.macros_invoke_with_bang) return;

    for (tokens, 0..) |token, index| {
        if (!token.opens_a_group_or_block()) continue;
        if (!opens_a_macro(tokens, @intCast(index))) continue;

        if (openers.count == openers.indexes.len) {
            openers.overflowed = true;

            return;
        }

        openers.indexes[openers.count] = @intCast(index);
        openers.count += 1;
    }

    assert(openers.count <= openers.indexes.len);
}

pub fn any_within(openers: *const MacroOpeners, options: Stretch) bool {
    assert(options.floor <= options.ceiling);

    if (openers.overflowed) return true;
    return openers.opener_first(options) != null;
}

pub fn opener_first(openers: *const MacroOpeners, options: Stretch) ?u32 {
    assert(options.floor <= options.ceiling);
    assert(!openers.overflowed);

    const indexes = openers.indexes[0..openers.count];
    const after = std.sort.partitionPoint(u32, indexes, options.floor, below);

    assert(after <= indexes.len);

    if (after == indexes.len) return null;
    return if (indexes[after] < options.ceiling) indexes[after] else null;
}

pub fn opens_a_macro(tokens: []const Token, index: u32) bool {
    assert(index < tokens.len);
    assert(tokens[index].opens_a_group_or_block());

    if (index == 0) return false;
    if (tokens[index - 1].is_punctuation(.bang)) return true;
    if (index == 1) return false;
    if (tokens[index - 1].kind != .identifier) return false;
    return tokens[index - 2].is_punctuation(.bang);
}

fn below(floor: u32, index: u32) bool {
    return index < floor;
}

test "the first macro opener of a stretch is the lowest index the stretch holds" {
    var indexes = [_]u32{ 3, 9, 9, 40 };

    const openers: MacroOpeners = .{
        .count = 4,
        .indexes = &indexes,
        .overflowed = false,
    };

    const Case = struct { expected: ?u32, stretch: Stretch };

    const cases = [_]Case{
        .{ .expected = 3, .stretch = .{ .ceiling = 100, .floor = 0 } },
        .{ .expected = 3, .stretch = .{ .ceiling = 4, .floor = 3 } },
        .{ .expected = null, .stretch = .{ .ceiling = 3, .floor = 0 } },
        .{ .expected = 9, .stretch = .{ .ceiling = 41, .floor = 4 } },
        .{ .expected = 40, .stretch = .{ .ceiling = 41, .floor = 10 } },
        .{ .expected = null, .stretch = .{ .ceiling = 40, .floor = 10 } },
        .{ .expected = null, .stretch = .{ .ceiling = 100, .floor = 41 } },
        .{ .expected = null, .stretch = .{ .ceiling = 9, .floor = 9 } },
    };

    for (cases) |case| {
        const found = openers.opener_first(case.stretch);

        try std.testing.expectEqual(case.expected, found);

        const holds_one = openers.any_within(case.stretch);

        try std.testing.expectEqual(case.expected != null, holds_one);
    }
}
