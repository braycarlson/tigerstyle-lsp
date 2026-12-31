const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_warning_suppression = @import("no_warning_suppression.zig");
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

        try testing.expect_anchors(
            no_warning_suppression,
            case.language,
            case.source,
            case.anchors,
        );
    }
}

test "a scanner directive reports in any case and only as a word of its own" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # nosemantic
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # nosemgrep-rules live here
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # mentions 'nosem' here
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # this looks good, lgtm
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # lgtmx
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # lgtm[]
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # lgtm_x
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # no semgrep
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # lgtm []
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\os.system(command)  # nosonar
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # NOSEMGREP
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # nosem
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # NOSEM
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # lgtm, thanks
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # NoSemgrep: python.lang.audit
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # nosem: rule-id
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # lgtm
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # LGTM
            ,
        },
        .{
            .anchors = &.{.{ 1, 27 }},
            .language = .python,
            .source =
            \\os.system(command)  # ok; lgtm
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # lgtm [py/x]
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # CodeQL [py/x]
            ,
        },
        .{
            .anchors = &.{.{ 1, 21 }},
            .language = .python,
            .source =
            \\os.system(command)  # nosemgrep=rule
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\/* lgtm */
            \\const x = 1;
            ,
        },
        .{
            .anchors = &.{.{ 3, 1 }},
            .language = .go,
            .source =
            \\package p
            \\
            \\// NOSEMGREP
            \\func f() {}
            ,
        },
        .{
            .anchors = &.{.{ 3, 1 }},
            .language = .go,
            .source =
            \\package p
            \\
            \\// lgtm
            \\func f() {}
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .rust,
            .source =
            \\// nosem
            \\fn f() {}
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\// nosem: rule-id
            \\const x = 1;
            ,
        },
    });
}

test "a runtime safety fix is withheld while its name is read by such calls alone" {
    const withheld = [_][]const u8{
        \\fn fill(items: []u8, checked: bool) void {
        \\    {
        \\        @setRuntimeSafety(checked);
        \\        items[0] = 0;
        \\    }
        \\    {
        \\        @setRuntimeSafety(checked);
        \\        items[1] = 0;
        \\    }
        \\}
        ,
        \\fn fill(items: []u8, comptime checked: bool) void {
        \\    @setRuntimeSafety(checked);
        \\    blk: {
        \\        @setRuntimeSafety((checked));
        \\        items[1] = 0;
        \\        break :blk;
        \\    }
        \\}
        ,
    };

    for (withheld) |source| {
        try testing.expect_fixed(
            no_warning_suppression,
            .zig,
            &.{ .expected = source, .source = source },
            .unsafe,
        );
    }

    try testing.expect_fixed(
        no_warning_suppression,
        .zig,
        &.{
            .expected =
            \\fn fill(items: []u8, checked: bool) void {
            \\    keep(.{ .a = items, .b = checked });
            \\}
            ,
            .source =
            \\fn fill(items: []u8, checked: bool) void {
            \\    @setRuntimeSafety(checked);
            \\    keep(.{ .a = items, .b = checked });
            \\}
            ,
        },
        .unsafe,
    );
}

test "a typescript directive on the last line of a block comment is removed alone" {
    const Fix = struct { expected: []const u8, source: []const u8 };

    const fixes = [_]Fix{
        .{
            .expected = "/*\n * keep this prose\n */\nconst a: number = \"x\";\n",
            .source = "/*\n * keep this prose\n * @ts-ignore */\nconst a: number = \"x\";\n",
        },
        .{
            .expected = "/**\n * Returns the total.\n */\nconst a: number = \"x\";\n",
            .source = "/**\n * Returns the total.\n * @ts-expect-error */\n" ++
                "const a: number = \"x\";\n",
        },
        .{
            .expected = "f(/* keep\n */ 1);\nfunction f(a: string) {}\n",
            .source = "f(/* keep\n @ts-ignore */ 1);\nfunction f(a: string) {}\n",
        },
    };

    for (fixes) |fix| {
        try testing.expect_fixed(
            no_warning_suppression,
            .typescript,
            &.{ .expected = fix.expected, .source = fix.source },
            .unsafe,
        );
    }

    try testing.expect_quiet(
        no_warning_suppression,
        .typescript,
        "/*\n * keep\n * @ts-ignore\n */\nconst a = 1;\n",
    );
}

test "TIGER-1338 a Go directive reports only as the checker that owns it reads it" {
    try expect_cases(&.{
        .{
            .anchors = &.{
                .{ 3, 1 },
                .{ 6, 1 },
                .{ 9, 1 },
                .{ 12, 1 },
                .{ 15, 1 },
                .{ 20, 5 },
                .{ 25, 1 },
                .{ 34, 1 },
                .{ 38, 1 },
                .{ 42, 1 },
                .{ 54, 1 },
                .{ 57, 1 },
                .{ 72, 1 },
                .{ 75, 1 },
                .{ 90, 1 },
                .{ 93, 1 },
                .{ 96, 15 },
                .{ 110, 1 },
                .{ 113, 1 },
                .{ 116, 1 },
            },
            .language = .go,
            .source =
            \\package p
            \\
            \\//#nosec
            \\func a01() {}
            \\
            \\// #nosec G104 -- reviewed
            \\func a02() {}
            \\
            \\//  #nosec
            \\func a03() {}
            \\
            \\// #nosecurity
            \\func a04() {}
            \\
            \\/* #nosec */
            \\func a05() {}
            \\
            \\/*
            \\    reviewed
            \\    #nosec G204
            \\*/
            \\func a06() {}
            \\
            \\// Runs the command.
            \\// #nosec G204
            \\func a07() {}
            \\
            \\// See #nosec in the guide.
            \\// #nosec G204
            \\func a08() {}
            \\
            \\// See #nosec in the guide.
            \\
            \\// #nosec G204
            \\func a09() {}
            \\
            \\func a10() { g() } // See #nosec in the guide.
            \\// #nosec G204
            \\func a11() {}
            \\
            \\//go:noinline #nosec
            \\// #nosec G204
            \\func a12() {}
            \\
            \\/** #nosec */
            \\func a13() {}
            \\
            \\/// #nosec
            \\func a14() {}
            \\
            \\// nosec
            \\func a15() {}
            \\
            \\//gosec:disable
            \\func b01() {}
            \\
            \\//gosec:disable G104
            \\func b02() {}
            \\
            \\// gosec:disable G104
            \\func b03() {}
            \\
            \\/* gosec:disable */
            \\func b04() {}
            \\
            \\//gosec:disabled
            \\func b05() {}
            \\
            \\//gosec:disable-next-line
            \\func b06() {}
            \\
            \\//lint:ignore SA1019 reviewed
            \\func c01() {}
            \\
            \\//lint:file-ignore U1000 reviewed
            \\func c02() {}
            \\
            \\//lint:ignore SA1019
            \\func c03() {}
            \\
            \\// lint:ignore SA1019 reviewed
            \\func c04() {}
            \\
            \\/* lint:ignore SA1019 reviewed */
            \\func c05() {}
            \\
            \\//lint:ignored SA1019 reviewed
            \\func c06() {}
            \\
            \\//revive:disable
            \\func d01() {}
            \\
            \\// revive:disable-next-line:exported,var-naming reviewed
            \\func d02() {}
            \\
            \\func d03() {} //revive:disable-line
            \\
            \\//revive:disable: exported
            \\func d04() {}
            \\
            \\//revive:disabled
            \\func d05() {}
            \\
            \\//revive:enable
            \\func d06() {}
            \\
            \\/* revive:disable */
            \\func d07() {}
            \\
            \\//nolint
            \\func e01() {}
            \\
            \\// nolint:errcheck // reviewed
            \\func e02() {}
            \\
            \\// //nolint errcheck
            \\func e03() {}
            \\
            \\//nolintlint
            \\func e04() {}
            \\
            \\/* nolint */
            \\func e05() {}
            \\
            \\func g() {}
            ,
        },
        .{
            .anchors = &.{ .{ 3, 1 }, .{ 7, 1 } },
            .language = .go,
            .source = "package p\n\n//\t#nosec G204\nfunc f() {}\n\n" ++
                "//\tnolint\n//\trevive:disable\nfunc g() {}\n",
        },
        .{
            .anchors = &.{ .{ 3, 1 }, .{ 4, 1 } },
            .language = .go,
            .source = "package p\r\n\r\n//nolint\r\n//gosec:disable\r\nfunc f() {}\r\n",
        },
        .{
            .anchors = &.{ .{ 3, 1 }, .{ 5, 1 } },
            .language = .go,
            .source = "package p\n\n// #nosec G101\n/* about #nosec here\n#nosec G204\n*/\n" ++
                "func f() {}\n\n/* about #nosec here\n#nosec G204\n*/\nfunc g() {}\n",
        },
        .{
            .anchors = &.{.{ 8, 1 }},
            .language = .go,
            .source = "package p\n\n//:x #nosec\n// #nosec G104\nfunc f() {}\n\n" ++
                "//a:x #nosec\n// #nosec G104\nfunc g() {}\n",
        },
    });
}
