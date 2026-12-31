const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_warning_suppression = @import("safety.zig").no_warning_suppression;
const testing = @import("testing.zig");
const Context = @import("context.zig");
const Fixture = testing.Fixture;
const Language = scylla.Language;
const Token = scylla.Token;

const Fix = struct {
    expected: []const u8,
    language: Language,
    source: []const u8,
};

const Sample = struct {
    language: Language,
    source: []const u8,
};

const directive = "/* NOSONAR */";
const directive_broken = "/* NOSONAR\n*/";
const marker = "NOSONAR";

const samples = [_]Sample{
    .{
        .language = .go,
        .source =
        \\package p
        \\
        \\import "os"
        \\
        \\const (
        \\    a = 1
        \\    b = 1.5
        \\)
        \\
        \\type T struct {
        \\    x []int `json:"x"`
        \\    y chan int
        \\}
        \\
        \\type I interface {
        \\    M(x int) (int, error)
        \\    ~int | string
        \\}
        \\
        \\func (t *T) f(x, y int, rest ...int) (z int, ok bool) {
        \\    x++
        \\    x <<= 1
        \\    if x > -y && !ok || x&^y == - -y {
        \\        return x - -y, nil != os.Args
        \\    }
        \\    switch v := <-t.y; v {
        \\    case 1:
        \\        t.x[0] = x & ^y
        \\    default:
        \\        go t.f(t.x[1:2]...)
        \\    }
        \\    for i := range 10 { x += i }
        \\    return +x, true
        \\}
        \\
        ,
    },
    .{
        .language = .javascript,
        .source =
        \\import { held } from "./held.js";
        \\const size = 1..toFixed(2) + +held - -held;
        \\let kept = held?.first ?? held.last;
        \\kept = held ? .5 : typeof held;
        \\function read(first, ...rest) {
        \\  if (first in rest) return first + ++kept;
        \\  return void 0, "x" + 'y' + /z/g.source;
        \\}
        \\async function* walk() { yield await read(); }
        \\const same = (held) => !held && held >>> 1;
        \\const near = 1. in rest || 2. + size;
        \\
        ,
    },
    .{
        .language = .odin,
        .source =
        \\package p
        \\
        \\import "core:os"
        \\
        \\A :: 1
        \\B :: 2.5
        \\
        \\Size :: struct {
        \\    width: int,
        \\    height: ^int,
        \\}
        \\
        \\foreign lib {
        \\    puts :: proc "c" (text: cstring) -> i32 ---
        \\    exit :: proc "c" (code: i32) ---
        \\}
        \\
        \\read :: proc(x: int, y := 1, rest: ..int) -> (z: int, ok: bool) {
        \\    if x > -y && !ok || x &~ y == - -y {
        \\        return x - -y, false
        \\    } else {
        \\        x := x
        \\        x += 1
        \\    }
        \\    switch x {
        \\    case 1:
        \\        x = 2
        \\    case 2 ..= 3:
        \\        fallthrough
        \\    case:
        \\        x = 4
        \\    }
        \\    for i in 0 ..< 10 { x += i }
        \\    defer os.exit(1)
        \\    held := os.args[1:]
        \\    return x, true
        \\}
        \\
        ,
    },
    .{
        .language = .rust,
        .source =
        \\use std::fmt;
        \\
        \\struct Held { size: String }
        \\
        \\fn read(first: u32, rest: &mut [u32]) -> Option<u32> {
        \\    let kept = b"x"[0] as u32 + first;
        \\    let range = 0..=kept;
        \\    if kept > 1 && !rest.is_empty() || first == 2 { return None; }
        \\    match first { 1 | 2 => Some(1), _ => rest.first().copied() }
        \\}
        \\
        ,
    },
};

fn expect_fixes(fixes: []const Fix) !void {
    assert(fixes.len > 0);

    for (fixes) |fix| {
        assert(fix.source.len > 0);

        errdefer std.debug.print("{s}\n", .{fix.source});

        try testing.expect_fixed(
            no_warning_suppression,
            fix.language,
            &.{ .expected = fix.expected, .source = fix.source },
            .unsafe,
        );
    }
}

fn expect_same_code(
    contexts: *const struct { after: *const Context, before: *const Context },
) !void {
    const after = contexts.after;
    const before = contexts.before;

    assert(before.tokens.len > 0);
    assert(before.front.language == after.front.language);

    try std.testing.expect(!before.front.has_diagnostics());
    try std.testing.expect(!after.front.has_diagnostics());

    var position: u32 = 0;

    for (before.tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        for (after.tokens[position..]) |held| {
            if (Token.is_significant(held.kind)) break;

            position += 1;
        }

        try std.testing.expect(position < after.tokens.len);

        const other = after.tokens[position];

        try std.testing.expectEqualStrings(before.text(token), after.text(other));

        position += 1;
    }

    for (after.tokens[position..]) |held| {
        try std.testing.expect(!Token.is_significant(held.kind));
    }
}

fn expect_removed(sample: *const Sample, original: *const Context, written: []const u8) !void {
    assert(sample.source.len > 0);
    assert(written.len > 0);

    const gpa = std.testing.allocator;

    errdefer std.debug.print("{s}\n", .{written});

    const fixed = try testing.fixed_once(
        no_warning_suppression,
        sample.language,
        written,
        .unsafe,
    );

    defer gpa.free(fixed);

    try std.testing.expectEqual(null, std.mem.find(u8, fixed, marker));

    var fixture: Fixture = undefined;
    try fixture.init(sample.language, fixed);
    defer fixture.deinit();

    try expect_same_code(&.{ .after = &fixture.context, .before = original });
}

test "TIGER-1336 a removed comment leaves the tokens and statements around it as they were" {
    const gpa = std.testing.allocator;

    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const source = sample.source;
        var end_last: u32 = 0;

        for (fixture.context.tokens) |token| {
            if (!Token.is_significant(token.kind)) continue;

            defer end_last = token.end();

            const is_broken = std.mem.findScalar(u8, source[end_last..token.offset], '\n') != null;
            const comment = if (is_broken) directive_broken else directive;

            const written = try std.mem.concat(gpa, u8, &.{
                source[0..end_last],
                comment,
                source[token.offset..],
            });

            defer gpa.free(written);

            try expect_removed(sample, &fixture.context, written);
        }
    }
}

test "TIGER-1336 a removed Go comment that held a line break leaves one" {
    try expect_fixes(&.{
        .{
            .expected = "package p\n\nfunc f() {\n\tx := g()\n\ty := g()\n}\n",
            .language = .go,
            .source = "package p\n\nfunc f() {\n\tx := g() /* #nosec\n\t*/ y := g()\n}\n",
        },
        .{
            .expected = "package p\n\nfunc f() {\n\tx := g()\n\ty := g()\n}\n",
            .language = .go,
            .source = "package p\n\nfunc f() {\n\tx := g()/*NOSONAR\n\n\t*/y := g()\n}\n",
        },
        .{
            .expected = "package p\r\n\r\nfunc f() {\r\n\tx()\r\n\ty()\r\n}\r\n",
            .language = .go,
            .source = "package p\r\n\r\nfunc f() {\r\n\tx() /* #nosec\r\n\t*/ y()\r\n}\r\n",
        },
        .{
            .expected = "package p\n\ntype T struct {\n\tx int\n\ty int\n}\n",
            .language = .go,
            .source = "package p\n\ntype T struct {\n\tx int /* NOSONAR\n\t*/ y int\n}\n",
        },
        .{
            .expected = "package p\n\nfunc f() {\n\tx()\n\ty()\n}\n",
            .language = .go,
            .source = "package p\n\nfunc f() {\n\tx() /* #nosec G104\n\treviewed */\n\ty()\n}\n",
        },
    });
}

test "TIGER-1336 a removed Odin comment leaves a line break only between two statements" {
    try expect_fixes(&.{
        .{
            .expected = "package p\n\nf :: proc() {\n\tx := g()\n\ty := g()\n}\n",
            .language = .odin,
            .source = "package p\n\nf :: proc() {\n\tx := g() /* NOSONAR\n\t*/ y := g()\n}\n",
        },
        .{
            .expected = "package p\n\nf :: proc() -> int {\n\treturn 1 + 2\n}\n",
            .language = .odin,
            .source = "package p\n\nf :: proc() -> int {\n\treturn 1 /* NOSONAR\n\t*/ + 2\n}\n",
        },
        .{
            .expected = "package p\n\nA :: 1\nB :: 2\n",
            .language = .odin,
            .source = "package p\n\nA :: 1 /* NOSONAR\n*/ B :: 2\n",
        },
    });
}

test "TIGER-1336 a removed comment leaves a space between two words it kept apart" {
    try expect_fixes(&.{
        .{
            .expected = "package p\n\nfunc f(x int) int { return x - -x }\n",
            .language = .go,
            .source = "package p\n\nfunc f(x int) int { " ++
                "return/* NOSONAR */x -/* NOSONAR */-x }\n",
        },
        .{
            .expected = "package p\n\nfunc f(x []int) int { return g(x[0], 1) }\n",
            .language = .go,
            .source = "package p\n\nfunc f(x []int) int { " ++
                "return g(/* NOSONAR */x[/* NOSONAR */0]/* NOSONAR */, 1/* NOSONAR */) }\n",
        },
        .{
            .expected = "package p\n\nfunc f(x1 T) int { return x1.y }\n",
            .language = .go,
            .source = "package p\n\nfunc f(x1 T) int { return x1./* NOSONAR */y }\n",
        },
        .{
            .expected = "const kept = 1 .toFixed(2);\n",
            .language = .javascript,
            .source = "const/* NOSONAR */kept = 1/* NOSONAR */.toFixed(2);\n",
        },
        .{
            .expected = "fn f() -> u32 { let x = 1; x }\n",
            .language = .rust,
            .source = "fn f() -> u32 { let/* NOSONAR */x = 1; x }\n",
        },
    });
}
