const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const bounded_loops = @import("bounded_loops.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;

const Case = struct {
    count: u32,
    language: Language,
    source: []const u8,
};

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    for (cases) |case| {
        assert(case.source.len > 0);

        var findings = try testing.analyze(bounded_loops, case.language, case.source);
        defer findings.deinit();

        if (findings.count() != case.count) std.debug.print("{s}\n", .{case.source});

        try std.testing.expectEqual(case.count, findings.count());
    }
}

test "a counter steps by any constant the file fixes above zero" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const s: u32 = 8;
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += s;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += 4 * 2;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += @sizeOf(u64);
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += @as(u32, 4);
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const K = struct { const step: u32 = 4; };
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += K.step;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const Walk = @This();
            \\const step: u32 = 4;
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += Walk.step;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\    const s = 3;
            \\
            \\    while (true) {
            \\        offset += s;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += count;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\var s: u32 = 8;
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += s;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const s: u32 = 0;
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += s;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn f() u32 { return 0; }
            \\const s = f();
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += s;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += @sizeOf(u64) - 8;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += 1 / 2;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const K = struct { var step: u32 = 4; };
            \\pub fn walk(count: u32) void {
            \\    var offset: u32 = 0;
            \\
            \\    while (true) {
            \\        offset += K.step;
            \\        if (offset >= 4096) break;
            \\    }
            \\    _ = count;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\const step = 8
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += step
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += 10 * time.Millisecond
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\const step = 8
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += int64(step)
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\var step = 8
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += step
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\const (
            \\    a = iota
            \\    b
            \\)
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += a
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\const a, b = 1, 0
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += b
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\import "time"
            \\
            \\func walk(count int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += time.Duration(count) * time.Millisecond
            \\        if offset >= 4096 {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\STEP = 8
            \\
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += STEP
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += 0.5
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\from typing import Final
            \\step: Final = 8
            \\
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += step
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\step = 8
            \\
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += step
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\STEP = 8
            \\STEP = 0
            \\
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += STEP
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\STEP = 8
            \\
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += STEP
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            \\
            \\def zero():
            \\    global STEP
            \\    STEP = 0
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += 0.0
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def walk(touch, count):
            \\    offset = 0
            \\
            \\    while True:
            \\        offset += 1 // 2
            \\        if offset >= 4096:
            \\            break
            \\
            \\        touch(offset)
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\const STEP: u32 = 8;
            \\
            \\pub fn walk(count: u32) {
            \\    let mut offset: u32 = 0;
            \\
            \\    loop {
            \\        offset += STEP;
            \\        if offset >= 4096 {
            \\            break;
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\const STEP: usize = 8;
            \\
            \\pub fn walk(count: u32) {
            \\    let mut offset: u32 = 0;
            \\
            \\    loop {
            \\        offset += STEP as u32;
            \\        if offset >= 4096 {
            \\            break;
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\pub fn walk(count: u32) {
            \\    let mut offset: u32 = 0;
            \\
            \\    loop {
            \\        offset += size_of::<u64>();
            \\        if offset >= 4096 {
            \\            break;
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\struct A;
            \\
            \\impl A {
            \\    const STEP: u32 = 8;
            \\
            \\    pub fn walk(&self) {
            \\        let mut offset: u32 = 0;
            \\
            \\        loop {
            \\            offset += Self::STEP;
            \\            if offset >= 4096 {
            \\                break;
            \\            }
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .rust,
            .source =
            \\static mut STEP: u32 = 8;
            \\
            \\pub fn walk(count: u32) {
            \\    let mut offset: u32 = 0;
            \\
            \\    loop {
            \\        offset += STEP;
            \\        if offset >= 4096 {
            \\            break;
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .rust,
            .source =
            \\const STEP: u32 = 0;
            \\
            \\pub fn walk(count: u32) {
            \\    let mut offset: u32 = 0;
            \\
            \\    loop {
            \\        offset += STEP;
            \\        if offset >= 4096 {
            \\            break;
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\const step = 8;
            \\
            \\export function walk(touch, count) {
            \\    let offset = 0;
            \\
            \\    while (true) {
            \\        offset += step;
            \\        if (offset >= 4096) break;
            \\        touch(offset);
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function walk(touch, count) {
            \\    let offset = 0;
            \\
            \\    while (true) {
            \\        offset += 1 / 2;
            \\        if (offset >= 4096) break;
            \\        touch(offset);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\let step = 8;
            \\
            \\export function walk(touch, count) {
            \\    let offset = 0;
            \\
            \\    while (true) {
            \\        offset += step;
            \\        if (offset >= 4096) break;
            \\        touch(offset);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\const step = f();
            \\
            \\export function walk(touch, count) {
            \\    let offset = 0;
            \\
            \\    while (true) {
            \\        offset += step;
            \\        if (offset >= 4096) break;
            \\        touch(offset);
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .odin,
            .source =
            \\package p
            \\
            \\STEP :: 8
            \\
            \\walk :: proc(count: int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += STEP
            \\        if offset >= 4096 do break
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .odin,
            .source =
            \\package p
            \\
            \\STEP : int : 8
            \\
            \\walk :: proc(count: int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += STEP
            \\        if offset >= 4096 do break
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .odin,
            .source =
            \\package p
            \\
            \\step := 8
            \\
            \\walk :: proc(count: int) {
            \\    offset := 0
            \\
            \\    for {
            \\        offset += step
            \\        if offset >= 4096 do break
            \\    }
            \\}
            ,
        },
    });
}

test "a bound the body declares afresh from fixed values is no written bound" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top = 10;
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top = max;
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const a = max;
            \\        const b = a + 1;
            \\        if (i > b) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        max = 10;
            \\        if (i > max) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        max = max + 1;
            \\        if (i > max) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top = i + 10;
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top = next();
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        max = 10;
            \\        if (i > max) break;
            \\        max = i + 9;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top = items.length;
            \\        if (i > top) break;
            \\        items.push(1);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    let b = 1;
            \\    while (true) {
            \\        i++;
            \\        const a = b;
            \\        if (i > a) break;
            \\        b = a + 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(max: number) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top: number = max;
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        n = len(buf)
            \\        if i > n:
            \\            break
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        n = len(buf)
            \\        if i > n:
            \\            break
            \\        buf.append(1)
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        max, z = i + 5, 1
            \\        if i > max:
            \\            break
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        for max in other:
            \\            pass
            \\        if i > max:
            \\            break
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        limit := max
            \\        if i > limit {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        var limit int = max
            \\        if i > limit {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        limit := int64(max)
            \\        if i > limit {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn f(max_start: u32) void {
            \\    var i: u32 = 0;
            \\    var max: u32 = max_start;
            \\    _ = &max;
            \\    const top: u32 = 9;
            \\    while (true) {
            \\        i += 1;
            \\        const limit: u32 = top + 1;
            \\        if (i > limit) break;
            \\    }
            \\}
            \\
            \\fn grow(p: *u32) void {
            \\    p.* += 1;
            \\}
            \\
            \\fn show(p: *const u32) void {
            \\    _ = p;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn f(max_start: u32) void {
            \\    var i: u32 = 0;
            \\    var max: u32 = max_start;
            \\    _ = &max;
            \\    const top: u32 = 9;
            \\    while (true) {
            \\        i += 1;
            \\        const limit = @as(u64, top);
            \\        if (i > limit) break;
            \\    }
            \\}
            \\
            \\fn grow(p: *u32) void {
            \\    p.* += 1;
            \\}
            \\
            \\fn show(p: *const u32) void {
            \\    _ = p;
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\pub fn f(mut max: u32) {
            \\    let mut i = 0;
            \\    loop {
            \\        i += 1;
            \\        let limit: u32 = max;
            \\        if i > limit { break; }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(nx):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        limit, ok = nx()
            \\        if i > limit:
            \\            break
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    limit, ok := next()
            \\    _ = ok
            \\    for {
            \\        i++
            \\        if i > limit {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        limit, ok := next()
            \\        _ = ok
            \\        if i > limit {
            \\            break
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const [top] = next();
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const { top } = next();
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    const { top } = o;
            \\    while (true) {
            \\        i++;
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f(max, items, o) {
            \\    let i = 0;
            \\    while (true) {
            \\        i++;
            \\        const top = 10;
            \\        if (i > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .rust,
            .source =
            \\fn f(mut n: u32) {
            \\    let mut i = 0;
            \\    loop {
            \\        i += 1;
            \\        let (top, _x) = next();
            \\        if i > top { break; }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn f() void {
            \\    var i: u32 = 0;
            \\    while (true) {
            \\        i += 1;
            \\        const top, const x = next();
            \\        _ = x;
            \\        if (i > top) break;
            \\    }
            \\}
            \\fn next() struct { u32, u32 } {
            \\    return .{ 1, 2 };
            \\}
            ,
        },
    });
}

test "an element store leaves a length bound and a resize or a borrow writes it" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        buf[i] = 1
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        buf.sort()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        buf.append(1)
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        buf[1:1] = [1, 2]
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        buf = buf + other
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        buf += other
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f(max, buf, other):
            \\    i = 0
            \\    while True:
            \\        i += 1
            \\        if i > len(buf):
            \\            break
            \\        del buf[0]
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        if i > len(buf) {
            \\            break
            \\        }
            \\        buf[i-1] = 1
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        if i > len(buf) {
            \\            break
            \\        }
            \\        set(&buf[0])
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        if i > len(buf) {
            \\            break
            \\        }
            \\        buf = append(buf, 1)
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f(max int, buf []int) {
            \\    i := 0
            \\    for {
            \\        i++
            \\        if i > max {
            \\            break
            \\        }
            \\        grow(&max)
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\pub fn f(max_start: u32) void {
            \\    var i: u32 = 0;
            \\    var max: u32 = max_start;
            \\    _ = &max;
            \\    const top: u32 = 9;
            \\    while (true) {
            \\        i += 1;
            \\        if (i > top) break;
            \\        show(&top);
            \\    }
            \\}
            \\
            \\fn grow(p: *u32) void {
            \\    p.* += 1;
            \\}
            \\
            \\fn show(p: *const u32) void {
            \\    _ = p;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\pub fn f(max_start: u32) void {
            \\    var i: u32 = 0;
            \\    var max: u32 = max_start;
            \\    _ = &max;
            \\    const top: u32 = 9;
            \\    while (true) {
            \\        i += 1;
            \\        if (i > max) break;
            \\        grow(&max);
            \\    }
            \\}
            \\
            \\fn grow(p: *u32) void {
            \\    p.* += 1;
            \\}
            \\
            \\fn show(p: *const u32) void {
            \\    _ = p;
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .rust,
            .source =
            \\pub fn f(mut max: u32) {
            \\    let mut i = 0;
            \\    loop {
            \\        i += 1;
            \\        if i > max { break; }
            \\        grow(&mut max);
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\pub fn f(mut max: u32) {
            \\    let mut i = 0;
            \\    loop {
            \\        i += 1;
            \\        if i > max { break; }
            \\        show(&max);
            \\    }
            \\}
            ,
        },
    });
}

test "a file level function the body calls writes the condition name" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\var looping = true
            \\
            \\func stop() {
            \\    looping = false
            \\}
            \\
            \\func run() {
            \\    for looping {
            \\        stop()
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\var looping = true
            \\
            \\func stop() {
            \\    looping = false
            \\}
            \\
            \\func run() {
            \\    looping := true
            \\    for looping {
            \\        stop()
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\var looping = true
            \\
            \\func stop() {
            \\    looping = false
            \\}
            \\
            \\func run(stop func()) {
            \\    for looping {
            \\        stop()
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\looping = True
            \\
            \\def stop():
            \\    global looping
            \\    looping = False
            \\
            \\def run():
            \\    while looping:
            \\        stop()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\looping = True
            \\
            \\def stop():
            \\    looping = False
            \\
            \\def run():
            \\    while looping:
            \\        stop()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\looping = True
            \\
            \\def stop():
            \\    global looping
            \\    looping = False
            \\
            \\def end():
            \\    stop()
            \\
            \\def run():
            \\    while looping:
            \\        end()
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\var looping = true;
            \\
            \\fn stop() void {
            \\    looping = false;
            \\}
            \\
            \\pub fn run() void {
            \\    while (looping) stop();
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\var looping = true;
            \\
            \\fn stop() void {}
            \\
            \\pub fn run() void {
            \\    while (looping) stop();
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .odin,
            .source =
            \\package p
            \\
            \\looping := true
            \\
            \\stop :: proc() {
            \\    looping = false
            \\}
            \\
            \\run :: proc() {
            \\    for looping {
            \\        stop()
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\let looping = true;
            \\
            \\function stop() {
            \\    looping = false;
            \\}
            \\
            \\export function run() {
            \\    while (looping) {
            \\        stop();
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\let looping = true;
            \\
            \\const stop = () => {
            \\    looping = false;
            \\};
            \\
            \\export function run() {
            \\    while (looping) {
            \\        stop();
            \\    }
            \\}
            ,
        },
    });
}

test "an assertion behind a prefix or last in a bare block exempts the next loop" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    try expect(true);
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    try std.testing.expect(true);
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    comptime assert(true);
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    {
            \\        assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    comptime {
            \\        assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    {
            \\        const b = 1;
            \\        _ = b;
            \\        assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    try expect(false);
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    {
            \\        assert(true);
            \\        _ = 1;
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    {
            \\        if (std.debug.runtime_safety) assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    {}
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    defer {
            \\        assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    blk: {
            \\        if (std.debug.runtime_safety) break :blk;
            \\        assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\const expect = std.testing.expect;
            \\
            \\pub fn f(a: bool) !void {
            \\    _ = a;
            \\    {
            \\        defer assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    {
            \\        assert(true);
            \\    }
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export async function f() {
            \\    await assert(true);
            \\    while (true) {}
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .odin,
            .source =
            \\package p
            \\
            \\f :: proc() {
            \\    {
            \\        assert(true)
            \\    }
            \\    for {
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f():
            \\    try:
            \\        assert True
            \\    except ValueError:
            \\        pass
            \\    while True:
            \\        work()
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    try {
            \\        assert(true);
            \\    } catch {}
            \\    while (true) {}
            \\}
            ,
        },
    });
}

test "two constants compare by value in every language" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while "x" != 'x':
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while "a" != r"a":
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while "a" != "\x61":
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while b"x" != b'x':
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while 1 != 1.0:
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while None == 0:
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .python,
            .source =
            \\def f():
            \\    while 2 < 1.5:
            \\        work()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f():
            \\    while "x" == 'x':
            \\        work()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f():
            \\    while 1 == 1.0:
            \\        work()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f():
            \\    while "x" != b"x":
            \\        work()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f():
            \\    while 1.5 < 2:
            \\        work()
            ,
        },
        .{
            .count = 1,
            .language = .python,
            .source =
            \\def f():
            \\    while 1e3 == 1000:
            \\        work()
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while ("x" !== 'x') {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (null === undefined) {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (null != undefined) {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (1 === "1") {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (null == 0) {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while ("x" === 'x') {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (null == undefined) {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (null !== undefined) {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while ("\x61" === "a") {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .javascript,
            .source =
            \\export function f() {
            \\    while (undefined === undefined) {
            \\        work();
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f() {
            \\    for "x" != `x` {
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .go,
            .source =
            \\package p
            \\
            \\func f() {
            \\    for "x" == `x` {
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .odin,
            .source =
            \\package p
            \\
            \\f :: proc() {
            \\    for "x" != `x` {
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .rust,
            .source =
            \\fn f() {
            \\    while "x" != r"x" {}
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .rust,
            .source =
            \\fn f() {
            \\    while "x" == r#"x"# {}
            \\}
            ,
        },
    });
}

test "a write through a cast or parentheses writes the condition name" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (i as number) = i + 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (<number>i) += 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (i!) = i + 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (i as number)++;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (<number>i)++;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        [i as any] = [i + 1];
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        ({ a: (i as any) } = { a: i + 1 });
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        ++(i as number);
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        ((i as any) as number) = 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (i satisfies number) -= 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        for ((i as any) of m) {}
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        g(i as number);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (s as any) = i as number;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        n2 = (i as number) + 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        (s[i as number]) = 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        if ((i as number) == 1) g();
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (i < n) {
            \\        s = <number>i;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (s.i < n) {
            \\        (s.i as number) = 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (s.i < n) {
            \\        (s.i!)++;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (s.i < n) {
            \\        (s.j as number) = 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (s.i < n) {
            \\        (s as any).i = 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(n: number, s: any, m: any): void {
            \\    let i = 0;
            \\    while (s.i < n) {
            \\        (<any>s).i++;
            \\    }
            \\}
            ,
        },
    });
}

test "a counter stepped through a cast or parentheses bounds its loop" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (count as number)++;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (<number>count)++;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        ++(count as number);
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (count) += 1;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (count as number) = count + 1;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    while (true) {
            \\        (s.count as number)++;
            \\        if (s.count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .typescript,
            .source =
            \\export class C {
            \\    count = 0;
            \\    f(top: number): void {
            \\        while (true) {
            \\            (this.count as number)++;
            \\            if (this.count > top) break;
            \\        }
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (count as number) += it.next();
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (s[count] as number)++;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    let z = 0;
            \\    while (true) {
            \\        if ((count as number)) ++z;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    let z = 0;
            \\    while (true) {
            \\        it.go((count));
            \\        ++z;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .typescript,
            .source =
            \\export function f(top: number, it: any, s: any): void {
            \\    let count = 0;
            \\    while (true) {
            \\        (count as number)--;
            \\        if (count > top) break;
            \\    }
            \\}
            ,
        },
    });
}

test "a saturating store moves a falling cursor only under a strict assertion" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\fn line_before(text: []const u8, edge: usize) ?usize {
            \\    _ = text;
            \\    return if (edge == 0) null else edge - 1;
            \\}
            \\
            \\fn scan(text: []const u8) void {
            \\    var edge = text.len;
            \\    while (line_before(text, edge)) |start| {
            \\        assert(start < edge);
            \\        edge = start -| 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn line_before(text: []const u8, edge: usize) ?usize {
            \\    _ = text;
            \\    return if (edge == 0) null else edge - 1;
            \\}
            \\
            \\fn scan(text: []const u8) void {
            \\    var edge = text.len;
            \\    while (line_before(text, edge)) |start| {
            \\        assert(start < edge);
            \\        edge = start -% 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn line_before(text: []const u8, edge: usize) ?usize {
            \\    _ = text;
            \\    return if (edge == 0) null else edge - 1;
            \\}
            \\
            \\fn scan(text: []const u8) void {
            \\    var edge = text.len;
            \\    while (line_before(text, edge)) |start| {
            \\        assert(start <= edge);
            \\        edge = start -| 1;
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\fn line_before(text: []const u8, edge: usize) ?usize {
            \\    _ = text;
            \\    return if (edge == 0) null else edge - 1;
            \\}
            \\
            \\fn scan(text: []const u8) void {
            \\    var edge = text.len;
            \\    while (line_before(text, edge)) |start| {
            \\        assert(start < edge);
            \\        edge = start - 1;
            \\    }
            \\}
            ,
        },
    });
}

test "a wrapping or saturating decrement never ends a call loop" {
    try expect_cases(&.{
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\fn drain(it: *Iterator) void {
            \\    var left: u32 = 9;
            \\    while (it.next()) |item| {
            \\        left -= 1;
            \\        use(item);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn drain(it: *Iterator) void {
            \\    var left: u32 = 9;
            \\    while (it.next()) |item| {
            \\        left -%= 1;
            \\        use(item);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn drain(it: *Iterator) void {
            \\    var left: u32 = 9;
            \\    while (it.next()) |item| {
            \\        left -|= 1;
            \\        use(item);
            \\    }
            \\}
            ,
        },
        .{
            .count = 1,
            .language = .zig,
            .source =
            \\fn drain(it: *Iterator) void {
            \\    var left: u32 = 9;
            \\    while (it.next()) |item| {
            \\        left = left -% 1;
            \\        use(item);
            \\    }
            \\}
            ,
        },
        .{
            .count = 0,
            .language = .zig,
            .source =
            \\fn drain(it: *Iterator) void {
            \\    var left: u32 = 9;
            \\    while (it.next()) |item| {
            \\        left = left - 1;
            \\        use(item);
            \\    }
            \\}
            ,
        },
    });
}

test "a doubly parenthesized receiver keeps its path and a trailing bang leaves the name" {
    const cases = [_]struct { named: []const u8, source: []const u8 }{
        .{
            .named = "((node)).parent is",
            .source = "while (((node)).parent) { node.seen = 1; }",
        },
        .{
            .named = "((node!)).parent is",
            .source = "while (((node!)).parent) { node.seen = 1; }",
        },
        .{ .named = " flag is", .source = "while ((flag)!) {}" },
        .{ .named = " flag is", .source = "while ((flag)!!) {}" },
        .{ .named = " flag is", .source = "while ((flag)! && other) {}" },
        .{ .named = " flag is", .source = "while ((flag)! as boolean) {}" },
    };

    for (cases) |case| {
        var findings = try testing.analyze(bounded_loops, .typescript, case.source);
        defer findings.deinit();

        try std.testing.expectEqual(1, findings.count());
        try std.testing.expect(std.mem.find(u8, findings.message(0), case.named) != null);
    }

    try testing.expect_quiet(
        bounded_loops,
        .typescript,
        "while (((node)).parent) { node = node.parent; }",
    );
}

test "TIGER-1904 a private python step bound twice is no constant" {
    const once =
        \\class A:
        \\    def walk(self, touch):
        \\        __STEP = 8
        \\        offset = 0
        \\
        \\        while True:
        \\            offset += __STEP
        \\            if offset >= 4096:
        \\                break
        \\
        \\            touch(offset)
        \\
    ;

    const twice =
        \\class A:
        \\    def walk(self, touch):
        \\        __STEP = 0
        \\        if touch:
        \\            __STEP = 8
        \\
        \\        offset = 0
        \\
        \\        while True:
        \\            offset += __STEP
        \\            if offset >= 4096:
        \\                break
        \\
        \\            touch(offset)
        \\
    ;

    try testing.expect_mangled_alike(bounded_loops, once, 0);
    try testing.expect_mangled_alike(bounded_loops, twice, 1);
}
