const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_nested_functions = @import("no_nested_functions.zig");
const testing = @import("../testing.zig");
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

        try testing.expect_anchors(no_nested_functions, case.language, case.source, case.anchors);
    }
}

test "an arrow handed to a wrapper through call, apply, or bind is a wrapper argument" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\(function (a) {
            \\    function inner(a) { return a; }
            \\    inner(1);
            \\}).apply(this, [1]);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\(function () {
            \\    function inner(a) { return a; }
            \\    inner(1);
            \\}.bind(this))();
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\(function () {
            \\    function inner(a) { return a; }
            \\    inner(1);
            \\}).call(this);
            ,
        },
    });
}

test "a function returned through await, new, a cast, or a sequence is a factory result" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\function f(o: number) {
            \\    const inner = (a: number) => a;
            \\    return inner as unknown;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function f(o) {
            \\    const inner = async (a) => a;
            \\    return await wrap(inner);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function f(o) {
            \\    const inner = (a) => a;
            \\    return new Proxy(o, inner);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function f(o) {
            \\    const inner = (a) => a;
            \\    return o.x = 1, inner;
            \\}
            ,
        },
    });
}

test "an arrow assigned to a member is no nested declaration" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function f(o) {
            \\    o.run = (a) => a;
            \\    o.run(1);
            \\    return o;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 11 }},
            .language = .javascript,
            .source =
            \\function f(o) {
            \\    const inner = (a) => a;
            \\    return inner(1) + o;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 5 }},
            .language = .javascript,
            .source =
            \\function f(o) {
            \\    function inner(a) { return a; }
            \\    return inner(1) + o;
            \\}
            ,
        },
    });
}
