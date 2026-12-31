const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const callback_last = @import("callback_last.zig");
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

        try testing.expect_anchors(callback_last, case.language, case.source, case.anchors);
    }
}

test "a this parameter is a receiver and never a callback before the end" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const run = function (this: () => void, id: string): void {};
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\class A { method(this: (value: number) => number, label: string): void {} }
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\class A {
            \\    static register(this: new (...args: unknown[]) => Widget, id: string): void {}
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 25 }},
            .language = .javascript,
            .source =
            \\function typed(order = (cb, value) => cb(value)) {}
            ,
        },
        .{
            .anchors = &.{.{ 1, 25 }},
            .language = .typescript,
            .source =
            \\function typed(order = (cb: () => void, value: number) => cb()) {}
            ,
        },
        .{
            .anchors = &.{.{ 1, 30 }},
            .language = .typescript,
            .source =
            \\function plain(this: Window, cb: () => void, id: string) {}
            ,
        },
    });
}

test "typescript reads a callback from the shape of its type rather than its text" {
    const source =
        \\type Listener = (value: number) => void;
        \\type Either = Listener | null;
        \\interface Called { (value: number): void }
        \\interface Keyed { on(value: number): void }
        \\export function listed(all: Array<() => void>, count: number) { void all; void count; }
        \\export function later(done: Promise<() => void>, count: number) { void done; void count; }
        \\export function keyed(held: Keyed, count: number) { void held; void count; }
        \\export function aliased(listener: Listener, count: number) { void listener; void count; }
        \\export function either(maybe: Either, count: number) { void maybe; void count; }
        \\export function called(signature: Called, count: number) { void signature; void count; }
        \\
    ;

    try testing.expect_anchors(callback_last, .typescript, source, &.{
        .{ 8, 25 },
        .{ 9, 24 },
        .{ 10, 24 },
    });
}
