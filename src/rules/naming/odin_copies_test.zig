const std = @import("std");
const assert = std.debug.assert;
const no_alias = @import("no_alias.zig");
const testing = @import("../testing.zig");

const declarations =
    \\package p
    \\
    \\import "core:strings"
    \\
    \\Kind :: enum { A, B }
    \\Point :: struct {
    \\    x, y: int,
    \\    change: proc(self: ^Point, by: int),
    \\    measure: proc(self: Point) -> int,
    \\    next: ^Point,
    \\    rows: []int,
    \\    table: [3]int,
    \\}
    \\Alias :: Point
    \\Box :: struct($T: typeid) { item: T }
    \\Choice :: union { int, Point }
    \\Fresh :: distinct [4]int
    \\Held :: struct { using inner: Inner }
    \\Inner :: struct { n: int, step: proc(self: ^Inner, by: int) }
    \\Low :: bit_field u8 { low: int | 4, high: int | 4 }
    \\Owner :: struct { using inner: ^Inner }
    \\Pair :: [2]int
    \\Points :: #soa[4]Point
    \\
    \\advance :: proc(count: ^int) {}
    \\change :: proc(data: ^[]int) {}
    \\make_rows :: proc() -> [2]int { return {} }
    \\
    \\
;

const aliased_steps: testing.Steps = .{
    .first = "package p\n\nstep_0 :: proc(self: ^Held, by: int)\n",
    .last = "\nHeld :: struct {{ attr: int, set: step_{[count]d} }}\n\n" ++
        "run :: proc(step: Held) {{\n\theld := step\n\theld->set(1)\n}}\n",
    .next = "step_{[index]d} :: step_{[before]d}\n",
};

const embedded_steps: testing.Steps = .{
    .first = "package p\n\nstep_0 :: struct { attr: int, set: proc(self: ^step_0, by: int) }\n",
    .last = "\nrun :: proc(step: step_{[count]d}) {{\n\theld := step\n\theld->set(1)\n}}\n",
    .next = "step_{[index]d} :: struct {{ using held_{[index]d}: step_{[before]d} }}\n",
};

fn deep_copies(gpa: std.mem.Allocator, count: u32) ![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\nrun :: proc(rows: ");

    for (0..count) |_| try source.appendSlice(gpa, "[1]");

    try source.appendSlice(gpa, "int) {\n\theld := rows\n\theld");

    for (0..count) |_| try source.appendSlice(gpa, "[0]");

    try source.appendSlice(gpa, " = 1\n}\n");

    return source.toOwnedSlice(gpa);
}

fn growing_copies(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\nPair :: struct { attr: int }\n\n");
    try source.appendSlice(gpa, "settled: Pair\n\n");

    for (0..count) |index| {
        try source.print(
            gpa,
            "read_{d} :: proc() -> int {{\n\theld := settled\n\treturn held.attr\n}}\n\n",
            .{index},
        );
    }

    try source.appendSlice(gpa, "several :: proc(held: Pair) {\n");

    for (0..count) |index| try source.print(gpa, "\tcopy_{d} := held\n", .{index});

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

test "TIGER-1647 an odin copy of a value is a variable of its own once a part of it changes" {
    const source = declarations ++
        \\named :: proc(alias: Alias, box: Box(int), fresh: Fresh, low: Low, pair: Pair) {
        \\    a := alias
        \\    a.table[1] = 1
        \\    b := box
        \\    b.item = 1
        \\    c := fresh
        \\    c[0] = 1
        \\    d := low
        \\    d.low = 1
        \\    e := pair
        \\    e[0] = 1
        \\}
        \\
        \\spelled :: proc(few: [dynamic; 4]int, kinds: [Kind]int, soa: #soa[4]Point, all: Points) {
        \\    a := few
        \\    a[1] = 1
        \\    b := kinds
        \\    b[.A] = 1
        \\    c := soa
        \\    c[0].x = 1
        \\    d := all
        \\    d.x[1] += 1
        \\}
        \\
        \\embedded :: proc(held: Held, owner: Owner) {
        \\    a := held
        \\    a.n = 1
        \\    b := held
        \\    b->step(1)
        \\    c := owner
        \\    c.inner = nil
        \\}
        \\
        \\numbers :: proc(grid: matrix[2, 2]f32, turn: quaternion128, held: any, rows: $A/[4]$T) {
        \\    a := grid
        \\    a[0, 1] = 1
        \\    b := turn
        \\    b.x = 1
        \\    c := held
        \\    c.id = int
        \\    d := rows
        \\    d[0] = rows[1]
        \\}
        \\
        \\literals :: proc() {
        \\    a, b, c := #soa[4]Point{}, [2]int{1, 2}, struct { x: int }{1}
        \\    d, e, f := matrix[2, 2]f32{1, 2, 3, 4}, Box(int){}, [dynamic; 4]int{1}
        \\    g := a
        \\    g[0].x = 1
        \\    h := b
        \\    h[0] = 1
        \\    i := c
        \\    i.x = 1
        \\    j := d
        \\    j[0, 0] = 1
        \\    k := e
        \\    k.item = 1
        \\    l := f
        \\    l[0] = 1
        \\}
        \\
        \\tagged :: proc(rows: [2]int) {
        \\    a, b := #line, rows
        \\    c, d := #partial [Kind]int{.A = 1}, rows
        \\    e, f := #force_inline make_rows(), #soa[2]Point{}
        \\    g := #sparse [Kind]int{.A = 1, .B = 2}
        \\    h := a
        \\    h += 1
        \\    i := b
        \\    i[0] = 1
        \\    j := c
        \\    j[.B] = 1
        \\    k := d
        \\    k[1] = 1
        \\    l := e
        \\    l[0] = 1
        \\    m := f
        \\    m[0].x = 1
        \\    n := g
        \\    n[.A] = 1
        \\}
        \\
        \\lent :: proc(choice: Choice, pair: Pair, point: Point) {
        \\    a := pair
        \\    part := a[:]
        \\    b := pair
        \\    for &value in b do value = 1
        \\    c := pair
        \\    for &value, index in (c) do value = index
        \\    d := choice
        \\    switch &v in d {
        \\    case int: v = 1
        \\    case Point: v.x = 1
        \\    }
        \\    e := choice
        \\    if held, ok := &e.(Point); ok do held.x = 1
        \\    f := point
        \\    f->change(1)
        \\}
        \\
        \\headers :: proc(list: #soa[dynamic]Point, rows: [dynamic]int, soa: #soa[]Point) {
        \\    a := list
        \\    a.x = nil
        \\    b := rows
        \\    b.allocator = {}
        \\    c := soa
        \\    c.x = nil
        \\    d := map[int]int{}
        \\    e := d
        \\    e.allocator = {}
        \\    f := rows
        \\    append(&f, 1)
        \\}
        \\
        \\settled :: proc(count: int) -> int {
        \\    rows: [dynamic]int
        \\    before := rows
        \\    append(&rows, count)
        \\    pair: Pair
        \\    kept := pair
        \\    pair[0] = count
        \\    return len(before) + kept[0]
        \\}
        \\
        \\fill :: proc(lanes: ^#simd[4]f32) {}
        \\
        \\filled :: proc() {
        \\    lanes: #simd[4]f32
        \\    before := lanes
        \\    fill(&lanes)
        \\    _ = before
        \\}
        \\
        \\around :: proc() -> int {
        \\    point: Point
        \\    point.x = 1
        \\    a := point
        \\    point.x = 2
        \\    return a.x
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .odin, source, &.{ .{ 91, 20 }, .{ 92, 41 } });
}

test "TIGER-1647 an odin copy that shares its state or never changes is an alias" {
    const source = declarations ++
        \\shared :: proc(point: Point, pointer: ^Point, builder: strings.Builder, open: $T) {
        \\    a := point
        \\    a.next.x = 1
        \\    b := point
        \\    b.rows[0] = 1
        \\    c := pointer
        \\    c.x = 1
        \\    d := builder
        \\    d.buf = nil
        \\    e := open
        \\    e[0] = 1
        \\    f := point
        \\    _ = f->measure()
        \\    for value in f.table do _ = value
        \\    g := point
        \\    g.next->change(1)
        \\}
        \\
        \\rows :: proc(soa: #soa[]Point, list: #soa[dynamic]Point, many: [^]int, d: map[int]int) {
        \\    a := soa
        \\    a[0].x = 1
        \\    b := list
        \\    b.x[0] = 1
        \\    c := many
        \\    c[0] = 1
        \\    table := d
        \\    table[0] = 1
        \\    e := soa[:]
        \\    f := e
        \\    f[0].x = 1
        \\}
        \\
        \\shadowed :: proc(held: [2]int) {
        \\    Pair :: []int
        \\    rows: Pair = nil
        \\    a := rows
        \\    a[0] = 1
        \\    for value in held do _ = value
        \\}
        \\
        \\tagged :: proc(rows: []int) {
        \\    a, b := #file, #simd[4]f32{}
        \\    c := a
        \\    d := b
        \\    e, f := #partial [Kind]int{.A = 1}, rows
        \\    g := f
        \\    g[0] = 1
        \\    _, _, _ = c, d, e
        \\}
        \\
        \\embedded :: proc(owner: Owner) {
        \\    a := owner
        \\    a.n = 1
        \\    b := owner
        \\    b->step(1)
        \\}
        \\
        \\lent :: proc(choice: ^Choice, list: [dynamic]int, data: []int, pair: Pair) {
        \\    a := choice
        \\    switch &v in a {
        \\    case int: v = 1
        \\    case Point: v.x = 1
        \\    }
        \\    b := list
        \\    part := b[:]
        \\    c := list
        \\    for &value in c do value = 1
        \\    d := pair
        \\    rest := data[d[0]:d[1]]
        \\    e := list
        \\    e[0] = 1
        \\    f := pair
        \\    for value in f do _ = value
        \\}
        \\
        \\taken :: proc(held: #soa^#soa[]Point) {
        \\    point: Point
        \\    point.x = 1
        \\    a := point
        \\    few: [dynamic; 4]int
        \\    b := few[:]
        \\    c := b
        \\    c[0] = 1
        \\    d := held
        \\    d.x = 1
        \\    _ = a
        \\}
        \\
        \\reads :: proc(choice: Choice, pair: Pair, point: Point, rows: []int) -> int {
        \\    a := point
        \\    total := 0
        \\    total = a.x
        \\    b := choice
        \\    switch v in b {
        \\    case int: total += v
        \\    case Point: total += v.x
        \\    }
        \\    c := pair
        \\    rows[c[0]] = 1
        \\    table: map[int]int
        \\    d := table
        \\    if total & 3 in d do total = 0
        \\    return total
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .odin, source, &.{
        .{ 30, 10 },
        .{ 32, 10 },
        .{ 34, 10 },
        .{ 36, 10 },
        .{ 38, 10 },
        .{ 40, 10 },
        .{ 43, 10 },
        .{ 48, 10 },
        .{ 50, 10 },
        .{ 52, 10 },
        .{ 54, 14 },
        .{ 57, 10 },
        .{ 64, 10 },
        .{ 71, 10 },
        .{ 72, 10 },
        .{ 73, 41 },
        .{ 74, 10 },
        .{ 80, 10 },
        .{ 82, 10 },
        .{ 87, 10 },
        .{ 92, 10 },
        .{ 94, 10 },
        .{ 96, 10 },
        .{ 98, 10 },
        .{ 100, 10 },
        .{ 107, 10 },
        .{ 110, 10 },
        .{ 112, 10 },
        .{ 118, 10 },
        .{ 121, 10 },
        .{ 126, 10 },
        .{ 129, 10 },
    });
}

test "TIGER-1647 an odin copy that changes deeper than the bound is an alias" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 15, 16, 17, 63, 64, 65, 200 }) |count| {
        const source = try deep_copies(gpa, count);
        defer gpa.free(source);

        if (count < 64) {
            try testing.expect_quiet(no_alias, .odin, source);
        } else {
            try testing.expect_anchors(no_alias, .odin, source, &.{.{ 4, 10 }});
        }
    }
}

test "TIGER-1647 an odin procedure type behind more aliases than the bound changes no copy" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 61, 62, 63, 200 }) |count| {
        const source = try testing.source_in_steps(gpa, count, aliased_steps);
        defer gpa.free(source);

        if (count < 62) {
            try testing.expect_quiet(no_alias, .odin, source);
        } else {
            try testing.expect_anchors(no_alias, .odin, source, &.{.{ count + 8, 10 }});
        }
    }
}

test "TIGER-1647 an odin procedure behind more embedded types than the bound changes no copy" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 7, 8, 9, 100 }) |count| {
        const source = try testing.source_in_steps(gpa, count, embedded_steps);
        defer gpa.free(source);

        if (count < 8) {
            try testing.expect_quiet(no_alias, .odin, source);
        } else {
            try testing.expect_anchors(no_alias, .odin, source, &.{.{ count + 6, 10 }});
        }
    }
}

test "TIGER-1647 an odin copy beside a using statement has the type its binding states" {
    const source =
        \\#+feature using-stmt
        \\package p
        \\
        \\Box :: struct { attr: int }
        \\Point :: struct { x: int }
        \\
        \\changed :: proc(point: Point, box: Box) -> int {
        \\    using box
        \\    copied := point
        \\    copied.x = attr
        \\    return copied.x
        \\}
        \\
        \\kept :: proc(point: Point, box: Box) -> int {
        \\    using box
        \\    copied := point
        \\    return copied.x + attr
        \\}
        \\
        \\shared :: proc(rows: []int, box: Box) -> int {
        \\    using box
        \\    copied := rows
        \\    copied[0] = attr
        \\    return copied[0]
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .odin, source, &.{ .{ 16, 15 }, .{ 22, 15 } });
}

test "TIGER-1647 odin copies of one value take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 500,
        .language = .odin,
        .path = "copies.odin",
        .source_of = growing_copies,
    });
}

test "TIGER-1647 an odin variable whose address the procedure takes is no alias" {
    const quiet = declarations ++
        \\run :: proc(data: []int, count: int, builder: strings.Builder) {
        \\    rest := data
        \\    change(&rest)
        \\    total := count
        \\    advance((&total))
        \\    text := builder
        \\    strings.write_byte(&text, 0)
        \\}
        \\
    ;

    const reported = declarations ++
        \\run :: proc(data: []int, count: int) {
        \\    rest := data
        \\    advance(&rest[0])
        \\    total := count
        \\    _ = total & count
        \\    before: []int
        \\    change(&before)
        \\    after := before
        \\    _ = after
        \\}
        \\
    ;

    try testing.expect_quiet(no_alias, .odin, quiet);
    try testing.expect_anchors(no_alias, .odin, reported, &.{
        .{ 30, 13 },
        .{ 32, 14 },
        .{ 36, 14 },
    });
}

test "TIGER-1647 an odin variable saved before the address of its original is taken is no alias" {
    const quiet = declarations ++
        \\shared: []int
        \\
        \\refill :: proc() {
        \\    change(&shared)
        \\}
        \\
        \\run :: proc(data: []int, count: int, builder: strings.Builder) {
        \\    data, count, builder := data, count, builder
        \\    before := data
        \\    change(&data)
        \\    total := count
        \\    advance((&count))
        \\    text := builder
        \\    strings.write_byte(&builder, 0)
        \\    held := shared
        \\    refill()
        \\    _ = len(before) + total + len(held) + len(text.buf)
        \\}
        \\
    ;

    const reported = declarations ++
        \\run :: proc(data: []int) {
        \\    data := data
        \\    change(&data)
        \\    before := data
        \\    advance(&data[0])
        \\    {
        \\        data: []int
        \\        change(&data)
        \\    }
        \\    _ = before
        \\}
        \\
    ;

    try testing.expect_quiet(no_alias, .odin, quiet);
    try testing.expect_anchors(no_alias, .odin, reported, &.{.{ 32, 15 }});
}
