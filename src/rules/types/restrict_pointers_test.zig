const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const restrict_pointers = @import("restrict_pointers.zig");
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

        try testing.expect_anchors(restrict_pointers, case.language, case.source, case.anchors);
    }
}

test "a function that leaves through a branch of a value is handed over" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand() void {
            \\    const adapter = AdapterType(u32);
            \\    register_all(&.{adapter.run});
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub const table = [_]*const fn (*anyopaque) void{AdapterType(u32).run};
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand(fast: bool) void {
            \\    register(if (fast) AdapterType(u32).run else AdapterType(u8).run);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand() void {
            \\    const table = [_]*const fn (*anyopaque) void{AdapterType(u32).run};
            \\    register_all(&table);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand() void {
            \\    register_all(&.{AdapterType(u32).run});
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand() void {
            \\    register_all(&.{ other, &AdapterType(u32).run });
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand(fast: bool) void {
            \\    register(switch (fast) {
            \\        true => AdapterType(u32).run,
            \\        false => AdapterType(u8).run,
            \\    });
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    register(if (fast) simd else scalar);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    register(if (fast) &simd else &scalar);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    hook.cb = if (fast) simd else scalar;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    use(.{ .cb = if (fast) simd else scalar });
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) *const fn (*anyopaque) void {
            \\    return if (fast) simd else scalar;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step: *const fn (*anyopaque) void = if (fast) simd else scalar;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    register(given orelse &simd);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = if (fast) scalar else simd;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = if (fast) scalar else if (!fast) scalar else simd;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 22 }},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn call(held: *u32) void {
            \\    const adapter = AdapterType(u32);
            \\    adapter.run(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 22 }},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn call(held: *u32) void {
            \\    use(.{AdapterType(u32).run(held)});
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 22 }},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand(fast: bool, held: *u32) void {
            \\    const step = if (fast) AdapterType(u32).run else AdapterType(u8).run;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 22 }},
            .language = .zig,
            .source =
            \\fn AdapterType(comptime T: type) type {
            \\    return struct {
            \\        value: T,
            \\
            \\        fn run(held: *anyopaque) void {
            \\            _ = held;
            \\        }
            \\    };
            \\}
            \\
            \\pub fn hand(held: *u32) void {
            \\    const step = AdapterType(u32).run;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = if (fast) simd else scalar;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = if (fast) &simd else &scalar;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    if (fast) simd(held) else scalar(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool) void {
            \\    const same = if (simd == held) 1 else 2;
            \\    use(same);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = (if (fast) simd else scalar);
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = if (fast) switch (fast) {
            \\        true => simd,
            \\        false => scalar,
            \\    } else scalar;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = given orelse &simd;
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = switch (fast) {
            \\        true => &simd,
            \\        false => &scalar,
            \\    };
            \\    step(held);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 14 }},
            .language = .zig,
            .source =
            \\fn simd(ptr: *anyopaque) void {
            \\    _ = ptr;
            \\}
            \\
            \\fn scalar(other: *u32) void {
            \\    _ = other;
            \\}
            \\
            \\pub fn go(fast: bool, held: *u32) void {
            \\    const step = switch (fast) {
            \\        true => if (fast) &simd else &scalar,
            \\        false => &scalar,
            \\    };
            \\    step(held);
            \\}
            ,
        },
    });
}
