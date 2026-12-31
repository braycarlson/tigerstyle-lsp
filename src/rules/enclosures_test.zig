const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const Language = scylla.Language;
const View = scylla.View;
const Form = enum { chain, closed, nested, word };
const depth_max: u32 = 5;
const languages = [_]Language{ .go, .javascript, .python, .zig };
const round_count: u32 = 200;

fn branch_text(language: Language) []const u8 {
    return switch (language) {
        .go => "if a > 1 {\n",
        .javascript, .zig => "if (a > 1) {\n",
        .python => "if a > 1:\n",
        else => unreachable,
    };
}

fn append_line(
    gpa: std.mem.Allocator,
    source: *std.ArrayList(u8),
    options: *const struct { depth: u32, text: []const u8 },
) !void {
    assert(options.depth <= depth_max);
    assert(options.text.len > 0);

    try source.appendNTimes(gpa, ' ', options.depth * 4);
    try source.appendSlice(gpa, options.text);
}

fn source_drawn(gpa: std.mem.Allocator, random: std.Random, language: Language) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, switch (language) {
        .go => "package p\n\nfunc run(a int) {\n",
        .javascript => "function run(a) {\n",
        .python => "def run(a):\n",
        .zig => "fn run(a: u32) void {\n",
        else => unreachable,
    });

    const close = if (language == .python) "\n" else "}\n";

    const word = switch (language) {
        .go, .python => "held(a)\n",
        else => "held(a);\n",
    };

    var depth: u32 = 1;

    for (0..24) |_| {
        switch (random.enumValue(Form)) {
            .chain => {
                if (depth == 1) continue;

                try append_line(gpa, &source, &.{ .depth = depth, .text = word });

                if (language == .python) {
                    try append_line(gpa, &source, &.{ .depth = depth - 1, .text = "elif a:\n" });
                } else {
                    try append_line(gpa, &source, &.{ .depth = depth - 1, .text = "} else " });
                    try source.appendSlice(gpa, branch_text(language));
                }
            },
            .closed => {
                if (depth == 1) continue;

                try append_line(gpa, &source, &.{ .depth = depth, .text = word });
                depth -= 1;
                try append_line(gpa, &source, &.{ .depth = depth, .text = close });
            },
            .nested => {
                if (depth == depth_max) continue;

                try append_line(gpa, &source, &.{ .depth = depth, .text = branch_text(language) });
                depth += 1;
            },
            .word => try append_line(gpa, &source, &.{ .depth = depth, .text = word }),
        }
    }

    try append_line(gpa, &source, &.{ .depth = depth, .text = word });

    for (0..depth) |_| {
        try source.appendSlice(gpa, close);
    }

    return source.toOwnedSlice(gpa);
}

fn head_of(context: *const Context, branch: View) View {
    assert(branch.category() == .branch);

    var first = branch;

    for (0..branch.index() + 1) |_| {
        const start = first.token_start();
        const continues = std.mem.eql(u8, context.front_text(start), "elif") or
            std.mem.eql(u8, context.front_text(start - 1), "else");

        if (!continues) return first;

        first = first.ancestor_of(.branch).?;
    }

    unreachable;
}

test "TIGER-1896 the first branch of a chain is the one that a climb by its words finds" {
    const gpa = std.testing.allocator;
    var random_source: std.Random.DefaultPrng = .init(1896);
    const random = random_source.random();

    for (languages) |language| {
        var chained_count: u32 = 0;

        for (0..round_count) |_| {
            const source = try source_drawn(gpa, random, language);
            defer gpa.free(source);

            errdefer std.debug.print("{s}\n", .{source});

            var fixture: testing.Fixture = undefined;
            try fixture.init(language, source);
            defer fixture.deinit();

            const context = &fixture.context;

            for (context.front.nodes_of(.branch)) |position| {
                const branch = context.view(position);
                const first = context.branch_first(branch);

                try std.testing.expectEqual(
                    head_of(context, branch).index(),
                    first.index(),
                );

                if (first.index() != branch.index()) chained_count += 1;
            }
        }

        try std.testing.expect(chained_count > round_count);
    }
}
