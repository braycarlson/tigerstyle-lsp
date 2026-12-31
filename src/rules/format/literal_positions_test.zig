const std = @import("std");
const assert = std.debug.assert;
const line_too_long = @import("line_too_long.zig");
const testing = @import("../testing.zig");
const scylla = @import("scylla");
const Language = scylla.Language;

const Case = struct {
    before: []const u8,
    language: Language,
    after: []const u8,
};

const literal: [120]u8 = @splat('a');
const split_advice = "split";

fn expect_advice(cases: []const Case, split: bool) !void {
    assert(cases.len > 0);

    const gpa = std.testing.allocator;

    for (cases) |case| {
        assert(case.before.len > 0);

        const source = try gpa.print("{s}{s}{s}\n", .{ case.before, &literal, case.after });
        defer gpa.free(source);

        errdefer std.debug.print("{s}", .{source});

        var findings = try testing.analyze(line_too_long, case.language, source);
        defer findings.deinit();

        try std.testing.expectEqual(1, findings.count());

        const advised = std.mem.find(u8, findings.message(0), split_advice) != null;

        try std.testing.expectEqual(split, advised);
        try std.testing.expect(std.mem.find(u8, findings.message(0), "cannot be wrapped") != null);
    }
}

test "a position that admits one string literal never advises splitting the string" {
    try expect_advice(
        &.{
            .{ .after = "\" {}", .before = "declare module \"", .language = .typescript },
            .{ .after = "\" };", .before = "export { x as \"", .language = .typescript },
            .{
                .after = "\" as y } from \"./m.js\";",
                .before = "import { \"",
                .language = .typescript,
            },
            .{
                .after = "\" };",
                .before = "import * as z from \"./m.js\" with { type: \"",
                .language = .typescript,
            },
            .{ .after = "\" = 1 }", .before = "enum E { \"", .language = .typescript },
            .{ .after = "\";", .before = "type T = \"", .language = .typescript },
            .{ .after = "\": string }", .before = "interface I { \"", .language = .typescript },
            .{ .after = "\": 1 };", .before = "const o = { \"", .language = .javascript },
            .{ .after = "\");", .before = "export const m = import(\"", .language = .javascript },
            .{ .after = "\");", .before = "export const r = require(\"", .language = .javascript },
            .{ .after = "\"", .before = "package p\n\nimport \"", .language = .go },
            .{
                .after = "\"`\n}",
                .before = "package p\n\ntype T struct {\n    A int `json:\"",
                .language = .go,
            },
            .{ .after = "\"", .before = "package p\n\nimport \"", .language = .odin },
            .{ .after = "\");", .before = "const a = @import(\"", .language = .zig },
            .{ .after = "\" fn f() void;", .before = "extern \"", .language = .zig },
            .{ .after = "\" {}", .before = "test \"", .language = .zig },
        },
        false,
    );
}

test "a string an expression can build advises splitting the string" {
    try expect_advice(
        &.{
            .{ .after = "\" }", .before = "enum F { A = \"", .language = .typescript },
            .{ .after = "\";", .before = "export const q = \"", .language = .typescript },
            .{ .after = "\");", .before = "export const t = f(\"", .language = .javascript },
            .{
                .after = "\");",
                .before = "export const s = require.resolve(\"",
                .language = .javascript,
            },
            .{
                .after = "\");",
                .before = "function f(require) {}\nconst u = new URL(\"",
                .language = .javascript,
            },
            .{ .after = "\"", .before = "package p\n\nvar a = \"", .language = .go },
            .{ .after = "\"", .before = "package p\n\nA :: \"", .language = .odin },
            .{ .after = "\";", .before = "const c = \"", .language = .zig },
            .{ .after = "\"", .before = "def f():\n    return \"", .language = .python },
        },
        true,
    );
}

test "a string alone on its line advises splitting it" {
    try expect_advice(
        &.{
            .{ .after = "\"\n)", .before = "call(\n    \"", .language = .python },
            .{ .after = "\",\n);", .before = "call(\n    \"", .language = .javascript },
        },
        true,
    );
}

test "a dotted chain inside an export declaration gets the ordinary message" {
    const chain = ".component.component.component.component.component.component" ++
        ".component.component.component.component";

    for ([_]Language{ .javascript, .typescript }) |language| {
        for ([_][]const u8{ "", "export " }) |lead| {
            const gpa = std.testing.allocator;

            const source = try gpa.print(
                "{s}function run(node) {{\n    return node{s}();\n}}\n",
                .{ lead, chain },
            );

            defer gpa.free(source);

            var findings = try testing.analyze(line_too_long, language, source);
            defer findings.deinit();

            try std.testing.expectEqual(1, findings.count());

            try std.testing.expect(
                std.mem.find(u8, findings.message(0), "cannot be wrapped") == null,
            );
        }
    }
}
