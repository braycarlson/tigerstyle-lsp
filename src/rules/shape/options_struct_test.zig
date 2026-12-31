const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const options_struct = @import("options_struct.zig");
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

        try testing.expect_anchors(options_struct, case.language, case.source, case.anchors);
    }
}

test "a parameter pair stays quiet only when its function leaves through the value" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn run(first: u32, second: u32) u32 {
            \\    return first + second;
            \\}
            \\
            \\fn combine(first: u32) u32 {
            \\    return first;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    register(if (fast) run else combine);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .odin,
            .source =
            \\package p
            \\
            \\run :: proc(first: u32, second: u32) -> u32 {
            \\    return first + second
            \\}
            \\
            \\go :: proc(fast: bool) {
            \\    register(run if fast else other)
            \\    register(fast ? run : other)
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\def run(first: int, second: int) -> int:
            \\    return first + second
            \\
            \\def go(fast):
            \\    register(run if fast else other)
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn go(fast: bool) {
            \\    register(if fast { run } else { other });
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\def run(first: int, second: int) -> int:
            \\    return first + second
            \\
            \\def go(fast):
            \\    return start(target=run if fast else other)
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\def run(first: int, second: int) -> int:
            \\    return first + second
            \\
            \\def go(fast):
            \\    return run if fast else other
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn pick() -> fn(u32, u32) -> u32 {
            \\    run
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn pick(a: bool) -> fn(u32, u32) -> u32 {
            \\    if a { run } else { other }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn go(a: bool) {
            \\    let step: fn(u32, u32) -> u32 = if a { run } else { other };
            \\    step(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 8 }},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn go() {
            \\    let step = { run };
            \\    step(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 13 }},
            .language = .odin,
            .source =
            \\package p
            \\
            \\run :: proc(first: u32, second: u32) -> u32 {
            \\    return first + second
            \\}
            \\
            \\go :: proc(fast: bool) {
            \\    step := run if fast else other
            \\    step(1, 2)
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 9 }},
            .language = .python,
            .source =
            \\def run(first: int, second: int) -> int:
            \\    return first + second
            \\
            \\def go(fast):
            \\    step = run if fast else other
            \\    return step(1, 2)
            ,
        },
        .{
            .anchors = &.{.{ 1, 8 }},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn go(fast: bool) {
            \\    let step = if fast { run } else { other };
            \\    step(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 8 }},
            .language = .zig,
            .source =
            \\fn run(first: u32, second: u32) u32 {
            \\    return first + second;
            \\}
            \\
            \\fn combine(first: u32) u32 {
            \\    return first;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = if (fast) run else combine;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 13 }},
            .language = .odin,
            .source =
            \\package p
            \\
            \\run :: proc(first: u32, second: u32) -> u32 {
            \\    return first + second
            \\}
            \\
            \\go :: proc(fast: bool) {
            \\    step := fast ? run : other
            \\    step(1, 2)
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 8 }},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn go(fast: bool) {
            \\    let step = match fast { true => run, false => other };
            \\    step(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 8 }},
            .language = .rust,
            .source =
            \\fn run(first: u32, second: u32) -> u32 {
            \\    first + second
            \\}
            \\
            \\fn go(a: bool) {
            \\    let step = if a { other } else if !a { run } else { other };
            \\    step(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 9 }},
            .language = .python,
            .source =
            \\def run(first: int, second: int) -> int:
            \\    return first + second
            \\
            \\def go(fast):
            \\    step = (run if fast else other)
            \\    return step(1, 2)
            ,
        },
    });
}
