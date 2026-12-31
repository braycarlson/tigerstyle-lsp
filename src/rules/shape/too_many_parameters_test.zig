const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("../testing.zig");
const too_many_parameters = @import("too_many_parameters.zig");
const Language = scylla.Language;

const Case = struct {
    anchors: []const [2]u32,
    language: Language,
    source: []const u8,
};

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    for (cases) |case| {
        assert(case.source.len > 0);

        errdefer std.debug.print("{s}\n", .{case.source});

        try testing.expect_anchors(too_many_parameters, case.language, case.source, case.anchors);
    }
}

test "an arrow stored by a logical assignment is measured like one stored by a plain one" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\let s;
            \\s += (a, b, c, d, e, f, g, h) => a;
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\let s;
            \\s ??= (a, b, c, d, e, f, g) => a;
            ,
        },
        .{
            .anchors = &.{.{ 2, 7 }},
            .language = .javascript,
            .source =
            \\let s;
            \\s &&= (a, b, c, d, e, f, g, h) => a;
            ,
        },
        .{
            .anchors = &.{.{ 1, 9 }},
            .language = .javascript,
            .source =
            \\o.s ??= (a, b, c, d, e, f, g, h) => a;
            ,
        },
        .{
            .anchors = &.{.{ 2, 7 }},
            .language = .javascript,
            .source =
            \\let s;
            \\s ??= (a, b, c, d, e, f, g, h) => a;
            ,
        },
        .{
            .anchors = &.{.{ 2, 7 }},
            .language = .typescript,
            .source =
            \\let s: any;
            \\s ||= (a, b, c, d, e, f, g, h) => a;
            ,
        },
        .{
            .anchors = &.{.{ 2, 5 }},
            .language = .javascript,
            .source =
            \\let s;
            \\s = (a, b, c, d, e, f, g, h) => a;
            ,
        },
    });
}

test "the this parameter of a type declaration takes no place in the count" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\function f(
            \\    this: Window,
            \\    a: number,
            \\    b: number,
            \\    c: number,
            \\    d: number,
            \\    e: number,
            \\    f: number,
            \\    g: number,
            \\) {}
            ,
        },
    });
}
