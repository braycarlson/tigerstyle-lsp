const std = @import("std");
const assert = std.debug.assert;
const testing = @import("../testing.zig");
const no_recursion = @import("no_recursion.zig");

const Call = struct {
    count: u32,
    members: [member_count_max]u32,
    source: u32,
};

const Graph = struct {
    calls: []const Call,

    fn closes(graph: *const Graph, options: struct { choice: u32, function: u32 }) bool {
        assert(options.choice < graph.choice_count());
        assert(options.function < function_count);

        var reaches: [function_count][function_count]bool = @splat(@splat(false));
        var rest = options.choice;

        for (graph.calls) |*call| {
            reaches[call.source][call.members[rest % call.count]] = true;
            rest = @divFloor(rest, call.count);
        }

        for (0..function_count) |middle| {
            for (0..function_count) |source| {
                if (!reaches[source][middle]) continue;

                for (0..function_count) |target| {
                    if (reaches[middle][target]) reaches[source][target] = true;
                }
            }
        }

        return reaches[options.function][options.function];
    }

    fn closes_always(graph: *const Graph, function: u32) bool {
        assert(function < function_count);

        for (0..graph.choice_count()) |choice| {
            if (!graph.closes(.{ .choice = @intCast(choice), .function = function })) return false;
        }

        return true;
    }

    fn choice_count(graph: *const Graph) u32 {
        var count: u32 = 1;

        for (graph.calls) |*call| count *= call.count;

        assert(count > 0);

        return count;
    }
};

const call_count_max: u32 = 7;
const closed_count_min: u32 = 80;
const function_count: u32 = 5;
const member_count_max: u32 = 3;
const round_count: u32 = 300;
const round_count_max: u32 = 3_000;
const text_size_max: u32 = 4_096;

test "an open group call agrees with a walk over every member it could pick" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    var closed_count: u32 = 0;

    for (0..round_count_max) |round| {
        const enough = round >= round_count and closed_count >= closed_count_min;
        if (enough) break;

        closed_count += try choices_agree(random.random());
    }

    try std.testing.expect(closed_count >= closed_count_min);
}

fn call_drawn(random: std.Random) Call {
    var members: [function_count]u32 = undefined;

    for (&members, 0..) |*member, index| member.* = @intCast(index);

    random.shuffle(u32, &members);

    const call: Call = .{
        .count = random.intRangeAtMost(u32, 1, member_count_max),
        .members = members[0..member_count_max].*,
        .source = random.uintLessThan(u32, function_count),
    };

    assert(call.members[0] != call.members[1]);

    return call;
}

fn choices_agree(random: std.Random) !u32 {
    var calls: [call_count_max]Call = undefined;
    const count = random.uintAtMost(u32, call_count_max);

    for (calls[0..count]) |*call| call.* = call_drawn(random);

    const graph: Graph = .{ .calls = calls[0..count] };
    var buffer: [text_size_max]u8 = undefined;
    const source = try source_of(&graph, &buffer);

    errdefer std.debug.print("{s}\n", .{source});

    var findings = try testing.analyze(no_recursion, .odin, source);
    defer findings.deinit();

    var closed_count: u32 = 0;

    for (0..function_count) |index| {
        const function: u32 = @intCast(index);
        const is_closed = graph.closes_always(function);
        var held: [128]u8 = undefined;

        const message = try std.mem.print(
            &held,
            "f{d} takes part in a call cycle; give it an explicit stack or a bound",
            .{function},
        );

        errdefer std.debug.print("f{d}\n", .{function});

        try std.testing.expectEqual(is_closed, findings.contains(message));

        if (is_closed) closed_count += 1;
    }

    try std.testing.expectEqual(closed_count, findings.count());

    return closed_count;
}

fn source_of(graph: *const Graph, buffer: []u8) ![]const u8 {
    assert(buffer.len == text_size_max);
    assert(graph.calls.len <= call_count_max);

    var writer: std.Io.Writer = .fixed(buffer);

    try writer.writeAll("package probe\n\nimport \"other:held\"\n\n");

    for (graph.calls, 0..) |*call, index| {
        if (call.count == 1) continue;

        try writer.print("g{d} :: proc{{", .{index});

        for (call.members[0..call.count], 0..) |member, position| {
            try writer.print("{s}f{d}", .{ if (position == 0) "" else ", ", member });
        }

        try writer.writeAll("}\n");
    }

    for (0..function_count) |function| {
        try writer.print("\nf{d} :: proc(n: int) {{\n", .{function});

        for (graph.calls, 0..) |*call, index| {
            if (call.source != function) continue;

            if (call.count == 1) {
                try writer.print("    f{d}(held.value)\n", .{call.members[0]});
            } else {
                try writer.print("    g{d}(held.value)\n", .{index});
            }
        }

        try writer.writeAll("}\n");
    }

    assert(writer.end <= buffer.len);

    return writer.buffered();
}
