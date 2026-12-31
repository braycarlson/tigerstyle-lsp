const std = @import("std");
const assert = std.debug.assert;
const no_recursion = @import("no_recursion.zig");
const testing = @import("../testing.zig");
const Call = struct { source: u32, style: Style, target: u32 };
const Counts = struct { closed: u32 = 0, split: u32 = 0 };

const Graph = struct {
    calls: []const Call,

    fn closes(graph: *const Graph, function: u32, reading: Reading) bool {
        assert(graph.calls.len <= call_count_max);
        assert(function < function_count);

        var reaches: [function_count][function_count]bool = @splat(@splat(false));

        for (graph.calls) |*call| {
            const is_dropped = reading == .by_type and call.style == .foreign;
            if (is_dropped) continue;

            reaches[call.source][call.target] = true;
        }

        for (0..function_count) |middle| {
            for (0..function_count) |source| {
                if (!reaches[source][middle]) continue;

                for (0..function_count) |target| {
                    if (reaches[middle][target]) reaches[source][target] = true;
                }
            }
        }

        return reaches[function][function];
    }
};

const Reading = enum { by_name, by_type };
const Style = enum { alias, direct, foreign };
const call_count_max: u32 = 9;
const function_count: u32 = 6;
const round_count: u32 = 300;
const text_size_max: u32 = 4_096;

test "the cycles of a graph agree with a walk over every path of its calls" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    var counts: Counts = .{};

    for (0..round_count) |_| try cycles_agree(random.random(), &counts);

    try std.testing.expect(counts.closed > round_count / 4);
    try std.testing.expect(counts.split > 0);
}

fn call_drawn(random: std.Random) Call {
    const target = random.uintLessThan(u32, function_count);
    const is_second = random.boolean();

    const style: Style = if (!is_second)
        .direct
    else if (is_selected_by_type(target))
        .foreign
    else
        .alias;

    return .{
        .source = random.uintLessThan(u32, function_count),
        .style = style,
        .target = target,
    };
}

fn cycles_agree(random: std.Random, counts: *Counts) !void {
    var calls: [call_count_max]Call = undefined;
    const count = random.uintAtMost(u32, call_count_max);

    for (calls[0..count]) |*call| call.* = call_drawn(random);

    const graph: Graph = .{ .calls = calls[0..count] };
    var buffer: [text_size_max]u8 = undefined;
    const source = try source_of(&graph, &buffer);

    errdefer std.debug.print("{s}\n", .{source});

    var findings = try testing.analyze(no_recursion, .rust, source);
    defer findings.deinit();

    var closed_count: u32 = 0;

    for (0..function_count) |index| {
        const function: u32 = @intCast(index);
        const is_closed = graph.closes(function, .by_type);
        var held: [128]u8 = undefined;

        const message = try std.mem.print(
            &held,
            "f{d} takes part in a call cycle; give it an explicit stack or a bound",
            .{function},
        );

        errdefer std.debug.print("f{d}\n", .{function});

        try std.testing.expectEqual(is_closed, findings.contains(message));

        if (is_closed) {
            closed_count += 1;
        } else if (graph.closes(function, .by_name)) {
            counts.split += 1;
        } else {}
    }

    try std.testing.expectEqual(closed_count, findings.count());

    counts.closed += closed_count;
}

fn is_selected_by_type(function: u32) bool {
    assert(function < function_count);

    return function % 2 == 1;
}

fn source_of(graph: *const Graph, buffer: []u8) ![]const u8 {
    assert(buffer.len == text_size_max);
    assert(graph.calls.len <= call_count_max);

    var writer: std.Io.Writer = .fixed(buffer);

    try writer.writeAll("struct T;\n");

    for (0..function_count) |index| {
        const function: u32 = @intCast(index);
        const is_method = is_selected_by_type(function);

        if (is_method) try writer.print("\nimpl Step{d}<u8> for T {{", .{function});

        try writer.print("\nfn f{d}(held: u8) {{\n    let other: u16 = 1;\n", .{function});

        for (graph.calls, 0..) |*call, position| {
            if (call.source != function) continue;

            const owner = if (is_selected_by_type(call.target)) "T::" else "";

            switch (call.style) {
                .alias => {
                    try writer.print("    let step{d} = f{d};\n", .{ position, call.target });
                    try writer.print("    step{d}(held);\n", .{position});
                },
                .direct => try writer.print("    {s}f{d}(held);\n", .{ owner, call.target }),
                .foreign => try writer.print("    {s}f{d}(other);\n", .{ owner, call.target }),
            }
        }

        try writer.writeAll(if (is_method) "}\n}\n" else "}\n");
    }

    assert(writer.end <= buffer.len);

    return writer.buffered();
}
