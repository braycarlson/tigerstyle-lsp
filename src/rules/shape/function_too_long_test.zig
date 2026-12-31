const std = @import("std");
const assert = std.debug.assert;
const function_too_long = @import("function_too_long.zig");
const testing = @import("../testing.zig");
const scylla = @import("scylla");
const Language = scylla.Language;

const Case = struct {
    anchors: []const [2]u32,
    closing: []const u8,
    language: Language,
    opening: []const u8,
};

const statement = "    step();\n";
const statement_count: u32 = 80;

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    const gpa = std.testing.allocator;

    for (cases) |case| {
        assert(case.opening.len > 0);

        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);

        try source.appendSlice(gpa, case.opening);

        for (0..statement_count) |_| try source.appendSlice(gpa, statement);

        try source.appendSlice(gpa, case.closing);

        errdefer std.debug.print("{s}\n", .{case.opening});

        try testing.expect_anchors(function_too_long, case.language, source.items, case.anchors);
    }
}

test "a lambda in the substitution of a tagged template is measured" {
    for ([_]Language{ .javascript, .typescript }) |language| {
        try expect_cases(&.{
            .{
                .anchors = &.{.{ 1, 1 }},
                .closing = "}};`;\n",
                .language = language,
                .opening = "const x = css`color: ${() => {\n",
            },
            .{
                .anchors = &.{},
                .closing = "}};`;\n",
                .language = language,
                .opening = "const x = `color: ${() => {\n",
            },
        });
    }

    try expect_cases(&.{
        .{
            .anchors = &.{.{ 1, 1 }},
            .closing = "}};`;\n",
            .language = .typescript,
            .opening = "const x = css<number>`color: ${() => {\n",
        },
    });
}

test "a named function expression is measured wherever it stands but in a test call" {
    for ([_]Language{ .javascript, .typescript }) |language| {
        try expect_cases(&.{
            .{
                .anchors = &.{.{ 1, 1 }},
                .closing = "}];\n",
                .language = language,
                .opening = "const x = [function inner() {\n",
            },
            .{
                .anchors = &.{},
                .closing = "}];\n",
                .language = language,
                .opening = "const x = [function () {\n",
            },
            .{
                .anchors = &.{},
                .closing = "});\n",
                .language = language,
                .opening = "describe(\"a\", function suite() {\n",
            },
        });
    }
}
