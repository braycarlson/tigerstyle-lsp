const std = @import("std");
const assert = std.debug.assert;
const no_alias = @import("no_alias.zig");
const testing = @import("../testing.zig");

const Frame = struct {
    each: []const u8,
    head: []const u8,
    typed: []const u8,
};

fn changed_go(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    return framed(gpa, count, &.{
        .each = "copy_{[index]d}.x = 1",
        .head = "package p\n\ntype point struct{ x int }\n\nfunc run() {\n\tvar ",
        .typed = " point\n\t",
    });
}

fn changed_odin(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    return framed(gpa, count, &.{
        .each = "copy_{[index]d}.x = 1",
        .head = "package p\n\nPoint :: struct { x: int }\n\nrun :: proc(",
        .typed = ": Point) {\n\t",
    });
}

fn framed(gpa: std.mem.Allocator, count: u32, comptime frame: *const Frame) ![]u8 {
    assert(count > 0);
    assert(frame.head.len > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, frame.head);
    try listed_names(gpa, &source, "held", count);
    try source.appendSlice(gpa, frame.typed);
    try listed_names(gpa, &source, "copy", count);
    try source.appendSlice(gpa, " := ");
    try listed_names(gpa, &source, "held", count);

    for (0..count) |index| {
        try source.print(gpa, "\n\t" ++ frame.each, .{ .index = index });
    }

    try source.appendSlice(gpa, "\n}\n");

    return source.toOwnedSlice(gpa);
}

fn listed_go(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    return framed(gpa, count, &.{
        .each = "use(copy_{[index]d})",
        .head = "package p\n\nfunc use(n int) {}\n\nfunc run(",
        .typed = " int) {\n\t",
    });
}

fn listed_names(
    gpa: std.mem.Allocator,
    source: *std.ArrayList(u8),
    stem: []const u8,
    count: u32,
) !void {
    assert(stem.len > 0);
    assert(count > 0);

    for (0..count) |index| {
        try source.print(gpa, "{s}{s}_{d}", .{ if (index > 0) ", " else "", stem, index });
    }
}

fn listed_odin(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    return framed(gpa, count, &.{
        .each = "use(copy_{[index]d})",
        .head = "package p\n\nuse :: proc(n: int) {}\n\nrun :: proc(",
        .typed = ": int) {\n\t",
    });
}

test "TIGER-1897 each pair of a go declaration list is an alias of its own" {
    const source =
        \\package p
        \\
        \\type point struct{ x int }
        \\
        \\func pairs(p, q point, n, m int) int {
        \\    a, b := p, q
        \\    var c, d = p, n
        \\    var e, f int = n, m
        \\    g, h := next(), n
        \\    k, _, l := n, m, (m)
        \\    return a.x + b.x + c.x + d + e + f + g + h + k + l
        \\}
        \\
        \\func next() int { return 1 }
        \\
    ;

    try testing.expect_anchors(no_alias, .go, source, &.{
        .{ 7, 16 },
        .{ 7, 19 },
        .{ 8, 20 },
        .{ 8, 23 },
        .{ 6, 13 },
        .{ 6, 16 },
        .{ 9, 21 },
        .{ 10, 16 },
        .{ 10, 23 },
    });
}

test "TIGER-1897 each pair of an odin declaration list is an alias of its own" {
    const source =
        \\package p
        \\
        \\Point :: struct { x: int }
        \\
        \\pairs :: proc(p, q: Point, n, m: int) -> int {
        \\    a, b := p, q
        \\    c, d: int = n, m
        \\    e, f, g := two(), n
        \\    h, i, j := n, two()
        \\    k, l, r, s := two(), n, 1
        \\    A, B :: 1, 2
        \\    return a.x + b.x + c + d + e + f + g + h + i + j + k + l + r + s + A + B
        \\}
        \\
        \\two :: proc() -> (int, int) { return 1, 2 }
        \\
        \\fallible :: proc(n: int) -> (x: int, ok: bool) {
        \\    a, b := maybe() or_return, n
        \\    return a + b, true
        \\}
        \\
        \\maybe :: proc() -> (int, bool) { return 1, true }
        \\
    ;

    try testing.expect_anchors(no_alias, .odin, source, &.{
        .{ 7, 17 },
        .{ 7, 20 },
        .{ 6, 13 },
        .{ 6, 16 },
        .{ 8, 23 },
        .{ 9, 16 },
        .{ 10, 26 },
        .{ 18, 32 },
    });
}

test "TIGER-1897 a pair of a go list keeps the exemptions of a declaration" {
    const source =
        \\package p
        \\
        \\type point struct{ x int }
        \\
        \\func bump(n *int) int { *n++; return *n }
        \\
        \\func changed(p, q, r point) int {
        \\    a, b, c := p, q, r
        \\    b.x = 1
        \\    r.x = 2
        \\    return a.x + b.x + c.x
        \\}
        \\
        \\func moved(n, m, o int) int {
        \\    prev, n, fresh := n, m, o
        \\    before, after := m, bump(&m)
        \\    return prev + n + fresh + before + after
        \\}
        \\
        \\func swapped(a, b int) int {
        \\    if a > b {
        \\        a, b := b, a
        \\        return a - b
        \\    }
        \\    return b - a
        \\}
        \\
        \\func written(n, m, o int) int {
        \\    a, b, c := n, m, o
        \\    b++
        \\    o = 3
        \\    return a + b + c
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .go, source, &.{
        .{ 8, 16 },
        .{ 15, 29 },
        .{ 29, 16 },
    });
}

test "TIGER-1897 a pair of an odin list keeps the exemptions of a declaration" {
    const source =
        \\package p
        \\
        \\Point :: struct { x: int }
        \\
        \\step :: proc(n: ^int) { n^ += 1 }
        \\
        \\moved :: proc(p, q: Point, n, m, o: int) -> int {
        \\    n, m, o := n, m, o
        \\    prev, fresh := n, m
        \\    n = 2
        \\    first, second := n, o
        \\    second += 1
        \\    before, after := o, m
        \\    step(&o)
        \\    a, b := p, q
        \\    b.x = 1
        \\    return prev + fresh + first + second + before + after + a.x + b.x
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .odin, source, &.{
        .{ 9, 23 },
        .{ 11, 22 },
        .{ 13, 25 },
        .{ 15, 13 },
    });
}

test "TIGER-1897 a changed copy of a listed go original is no alias if it holds the value" {
    const source =
        \\package p
        \\
        \\type point struct{ x int }
        \\type cell struct{ n *int }
        \\
        \\var a0, b0 point
        \\var c0, d0 point = point{}, point{}
        \\var e0, f0 = point{}, &point{}
        \\const g0, h0 = 1, 2
        \\const i0 int = 3
        \\
        \\func use() (int, *point) {
        \\    a, b := a0, b0
        \\    a.x, b.x = 1, 2
        \\    c, d := c0, d0
        \\    c.x, d.x = 1, 2
        \\    e, f := e0, f0
        \\    e.x, f.x = 1, 2
        \\    var k, l point
        \\    m, n := k, l
        \\    m.x = 1
        \\    n.x = 1
        \\    var o, q *point
        \\    r, s := o, q
        \\    r.x = 1
        \\    s.x = 1
        \\    u, v := g0, i0
        \\    return a.x + b.x + c.x + d.x + e.x + m.x + n.x + r.x + s.x + u + v + h0, f
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .go, source, &.{
        .{ 17, 17 },
        .{ 24, 13 },
        .{ 24, 16 },
        .{ 27, 13 },
        .{ 27, 17 },
    });
}

test "TIGER-1897 a long go declaration list takes time in proportion to its pairs" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 1_000,
        .language = .go,
        .path = "listed.go",
        .source_of = listed_go,
    });
}

test "TIGER-1897 a long odin declaration list takes time in proportion to its pairs" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 50,
        .language = .odin,
        .path = "listed.odin",
        .source_of = listed_odin,
    });
}

test "TIGER-1897 a long go list of changed copies takes time in proportion to its pairs" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 500,
        .language = .go,
        .path = "changed.go",
        .source_of = changed_go,
    });
}

test "TIGER-1897 a long odin list of changed copies takes time in proportion to its pairs" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 500,
        .language = .odin,
        .path = "changed.odin",
        .source_of = changed_odin,
    });
}
