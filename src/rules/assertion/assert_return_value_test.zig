const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const languages = @import("../../linter.zig").languages;
const testing = @import("../testing.zig");
const Language = scylla.Language;
const returned_padding_count: u32 = 20;

const go_steps: testing.Steps = .{
    .first = "package p\n\ntype step_0 int32\n",
    .last = "\nfunc run(x int64) step_{[count]d} {{ return step_{[count]d}(x) }}\n",
    .next = "type step_{[index]d} step_{[before]d}\n",
};

const odin_steps: testing.Steps = .{
    .first = "package p\n\nstep_0 :: distinct i32\n",
    .last = "\nrun :: proc(x: i64) -> step_{[count]d} {{ return step_{[count]d}(x) }}\n",
    .next = "step_{[index]d} :: distinct step_{[before]d}\n",
};

fn returned_odin(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);
    assert(count <= std.math.maxInt(u16));

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\nrun :: proc(n: int) -> (");

    for (0..count) |index| {
        try source.appendSlice(gpa, if (index == 0) "int" else ", int");
    }

    try source.appendSlice(gpa, ") {");

    for (0..count) |index| {
        try source.print(gpa, "\n\theld_{d} := n", .{index});
        try source.appendNTimes(gpa, ';', returned_padding_count);
    }

    for (0..count) |index| {
        try source.print(gpa, "{s} held_{d}", .{ if (index == 0) "\n\treturn" else ",", index });
    }

    try source.appendSlice(gpa, "\n}\n");

    return source.toOwnedSlice(gpa);
}

fn expect_count(language: Language, source: []const u8, count: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(count <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(assert_return_value, language, source);
    defer findings.deinit();

    if (findings.count() != count) findings.print();

    try std.testing.expectEqual(count, findings.count());
}

fn go_conversions(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\n");

    for (0..count) |index| {
        try source.print(
            gpa,
            "type count_{d} int32\n\nfunc run_{d}(x int64) count_{d} {{ return count_{d}(x) }}\n\n",
            .{ index, index, index, index },
        );
    }

    return source.toOwnedSlice(gpa);
}

fn odin_conversions(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\n");

    for (0..count) |index| {
        try source.print(
            gpa,
            "Count_{d} :: distinct i32\n\n" ++
                "run_{d} :: proc(x: i64) -> Count_{d} {{ return Count_{d}(x) }}\n\n",
            .{ index, index, index, index },
        );
    }

    return source.toOwnedSlice(gpa);
}

test "go and odin multi value returns that compute nothing are quiet" {
    const go_quiet = [_][]const u8{
        "package p\n\nfunc pair(a, b int) (int, int) {\n\treturn a, b\n}\n",
        "package p\n\nfunc pair() (int, int) {\n\treturn 0, getCharError\n}\n",
        "package p\n\nfunc pair(input S) (int, int) {\n\treturn 0, input.Length()\n}\n",
        "package p\n\nfunc checked(a, b int) (int, int) {\n\tx := a * 2\n" ++
            "\tassert(x > 0)\n\tlog(x)\n\treturn x, b\n}\n",
    };

    for (go_quiet) |source| {
        try expect_count(.go, source, 0);
    }

    const odin_quiet = [_][]const u8{
        "package p\n\npair :: proc(a, b: int) -> (int, int) {\n\treturn a, b\n}\n",
        "package p\n\nrun :: proc(stdout: []u8) -> (int, bool, []u8) {\n" ++
            "\treturn 0, false, stdout[0:]\n}\n",
        "package p\n\nvisit :: proc() -> (int, int) {\n\treturn 1, empty()\n}\n",
    };

    for (odin_quiet) |source| {
        try expect_count(.odin, source, 0);
    }

    try expect_count(
        .go,
        "package p\n\nfunc pair(a, b int) (int, int) {\n\treturn a * 2, b\n}\n",
        1,
    );
    try expect_count(
        .go,
        "package p\n\nfunc pair(a, b int) (int, int) {\n\treturn a, b * 2\n}\n",
        1,
    );
    try expect_count(
        .odin,
        "package p\n\npair :: proc(a, b: int) -> (int, int) {\n\treturn a * 2, b\n}\n",
        1,
    );
}

test "odin value and error multi returns are fallible" {
    const quiet = [_][]const u8{
        "package p\n\nf :: proc(x: int) -> (int, os.Error) {\n\treturn x * 2, nil\n}\n",
        "package p\n\nf :: proc(x: int) -> (int, mem.Allocator_Error) {\n" ++
            "\treturn x * 2, .None\n}\n",
        "package p\n\nread :: proc \"contextless\" (fd: Fd, buf: []u8) -> (int, Errno) {\n" ++
            "\treturn 0, cast(Errno)result\n}\n",
        "package p\n\n_OS_Errno :: distinct int\n" ++
            "_stderr_write :: proc(ret: i64) -> (int, _OS_Errno) {\n\treturn int(ret), 0\n}\n",
        "package p\n\nf :: proc(x: int) -> (n: int, err: os.Error) {\n" ++
            "\tn = x * 2\n\treturn\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.odin, source, 0);
    }
}

test "go and odin named results and bare returns are checked" {
    const go_reported = [_][]const u8{
        "package p\n\nfunc f(x int) (y int) {\n\treturn x * 2\n}\n",
        "package p\n\nfunc f(x int) (a, b int) {\n\treturn x * 2, x\n}\n",
        "package p\n\nfunc f(x int) (y int) {\n\ty = x * 2\n\treturn\n}\n",
        "package p\n\nfunc f(x int) (a, b int) {\n\ta = x * 2\n\tb = x\n\treturn\n}\n",
        "package p\n\nfunc f(x int) (y int) {\n\ty += x\n\treturn\n}\n",
        "package p\n\nfunc f(x int) (errors int, total int) {\n\treturn x * 2, x\n}\n",
    };

    for (go_reported) |source| {
        try expect_count(.go, source, 1);
    }

    const go_quiet = [_][]const u8{
        "package p\n\nfunc f(x int) (y int) {\n\ty = x\n\treturn\n}\n",
        "package p\n\nfunc f(x int) (n int, err error) {\n\tn = x * 2\n\treturn\n}\n",
        "package p\n\nfunc f(x int) (val int, ok bool) {\n\tval = x * 2\n\treturn\n}\n",
        "package p\n\nfunc f(x int) (y int) {\n\ty = x * 2\n\tassert(y > 0)\n\treturn\n}\n",
        "package p\n\nfunc f(s string) (out string, n int) {\n\treturn s + \"!\", 0\n}\n",
    };

    for (go_quiet) |source| {
        try expect_count(.go, source, 0);
    }

    const odin_reported = [_][]const u8{
        "package p\n\nf :: proc(x: int) -> (y: int) {\n\treturn x * 2\n}\n",
        "package p\n\nf :: proc(x: int) -> (y: int) {\n\ty = x * 2\n\treturn\n}\n",
        "package p\n\nf :: proc(x: int) -> (a, b: int) {\n\ta = x * 2\n\treturn\n}\n",
    };

    for (odin_reported) |source| {
        try expect_count(.odin, source, 1);
    }

    try expect_count(
        .odin,
        "package p\n\nf :: proc(x: int) -> (y: int) {\n\ty = x\n\treturn\n}\n",
        0,
    );
}

test "go and odin numeric conversion calls count as casts" {
    try expect_count(.go, "package p\n\nfunc narrow(x int64) int32 {\n\treturn int32(x)\n}\n", 1);
    try expect_count(
        .odin,
        "package p\n\nnarrow :: proc(x: i64) -> i32 {\n\treturn i32(x)\n}\n",
        1,
    );
    try expect_count(
        .odin,
        "package p\n\nnarrow :: proc(x: i64) -> i32 {\n\treturn cast(i32)x\n}\n",
        1,
    );
    try expect_count(
        .go,
        "package p\n\nfunc checked(x int64) int32 {\n\tassert(x < 100)\n\tlog(x)\n" ++
            "\treturn int32(x)\n}\n",
        0,
    );
    try expect_count(
        .go,
        "package p\n\nfunc method(f Foo, x int64) int32 {\n\treturn f.int32(x)\n}\n",
        0,
    );
}

test "panic and unreachable guards assert the returned value" {
    const quiet = [_]struct { Language, []const u8 }{
        .{
            .go,
            "package p\n\nfunc double(x int) int {\n\ty := x * 2\n" ++
                "\tif y < 0 {\n\t\tpanic(\"neg\")\n\t}\n\treturn y\n}\n",
        },
        .{
            .go,
            "package p\n\nfunc double(x int) int {\n\ty := x * 2\n" ++
                "\tif y < 0 {\n\t\tpanic(\"neg\")\n\t}\n\tlog(y)\n\treturn y\n}\n",
        },
        .{
            .rust,
            "fn double(x: i32) -> i32 {\n    let y = x * 2;\n" ++
                "    if y < 0 { panic!(\"neg\"); }\n    log(y);\n    y\n}\n",
        },
        .{
            .rust,
            "fn double(x: i32) -> i32 {\n    let y = x * 2;\n" ++
                "    if y < 0 { unreachable!(); }\n    log(y);\n    y\n}\n",
        },
        .{
            .zig,
            "fn double(x: i32) i32 {\n    const y = x * 2;\n" ++
                "    if (y < 0) @panic(\"neg\");\n    return y;\n}\n",
        },
        .{
            .zig,
            "fn double(x: i32) i32 {\n    const y = x * 2;\n" ++
                "    if (y > 10) unreachable;\n    std.debug.print(\"{d}\\n\", .{y});\n" ++
                "    return y;\n}\n",
        },
        .{
            .odin,
            "package p\n\ndouble :: proc(x: int) -> int {\n\ty := x * 2\n" ++
                "\tif y < 0 {\n\t\tpanic(\"neg\")\n\t}\n\treturn y\n}\n",
        },
        .{
            .odin,
            "package p\n\ndouble :: proc(x: int) -> int {\n\ty := x * 2\n" ++
                "\tif y < 0 do panic(\"neg\")\n\tlog(y)\n\treturn y\n}\n",
        },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }

    const reported = [_]struct { Language, []const u8 }{
        .{
            .go,
            "package p\n\nfunc double(x, other int) int {\n\ty := x * 2\n" ++
                "\tif other < 0 {\n\t\tpanic(\"neg\")\n\t}\n\tlog(y)\n\treturn y\n}\n",
        },
        .{
            .go,
            "package p\n\nfunc double(x int) int {\n\ty := x * 2\n" ++
                "\tif y < 0 {\n\t\tpanic(\"neg\")\n\t} else {\n\t\tlog(y)\n\t}\n\treturn y\n}\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "rust go and odin numeric return type aliases are followed" {
    const reported = [_]struct { Language, []const u8 }{
        .{ .rust, "type Count = u32;\nfn f(x: Count) -> Count {\n    return x * 2;\n}\n" },
        .{ .rust, "pub type Count = u32;\nfn f(x: Count) -> Count {\n    return x * 2;\n}\n" },
        .{ .go, "package p\n\ntype Count = int\nfunc f(x Count) Count {\n\treturn x * 2\n}\n" },
        .{ .go, "package p\n\ntype Count int\nfunc f(x Count) Count {\n\treturn x * 2\n}\n" },
        .{
            .go,
            "package p\n\ntype (\n\tCount int\n)\nfunc f(x Count) Count {\n\treturn x * 2\n}\n",
        },
        .{
            .odin,
            "package p\n\nCount :: distinct int\nf :: proc(x: Count) -> Count {\n" ++
                "\treturn x * 2\n}\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }

    try expect_count(
        .rust,
        "type Name = String;\nfn f(x: Name) -> Name {\n    return x;\n}\n",
        0,
    );
    try expect_count(
        .go,
        "package p\n\ntype Name string\nfunc f(x Name) Name {\n\treturn x + \"!\"\n}\n",
        0,
    );
    try expect_count(
        .odin,
        "package p\n\nName :: distinct string\nf :: proc(x: Name) -> Name {\n\treturn x\n}\n",
        0,
    );
}

test "rust closures bound to a name are checked" {
    const reported = [_][]const u8{
        "fn main() {\n    let g = |x: u32| x * 2;\n}\n",
        "fn main() {\n    let g = |x: u32| { x * 2 };\n}\n",
        "fn main() {\n    let g = |x: u32| -> u32 { return x * 2; };\n}\n",
        "fn main() {\n    let g = |x: u32| { let y = x * 2; y };\n}\n",
    };

    for (reported) |source| {
        try expect_count(.rust, source, 1);
    }

    const quiet = [_][]const u8{
        "fn main() {\n    let g = |x: u32| x;\n}\n",
        "fn main() {\n    let g = |x: u32| { x * 2; };\n}\n",
        "fn main() {\n    let g = |x: u32| -> String { format!(\"{}\", x * 2) };\n}\n",
        "fn main() {\n    let g = |x: u32| { assert!(x < 10); x * 2 };\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.rust, source, 0);
    }
}

test "typescript async functions typed promise of number are checked" {
    const reported = [_][]const u8{
        "async function spelled(x: number): Promise<number> {\n    return x * 2;\n}\n",
        "const arrow = async (x: number): Promise<number> => x * 2;\n",
        "async function opt(x: number): Promise<number | null> {\n    return x * 2;\n}\n",
        "type NumPromise = Promise<number>;\n" ++
            "async function aliased(x: number): NumPromise {\n    return x * 2;\n}\n",
    };

    for (reported) |source| {
        try expect_count(.typescript, source, 1);
    }

    try expect_count(
        .typescript,
        "async function text(x: number): Promise<string> {\n    return String(x * 2);\n}\n",
        0,
    );
    try expect_count(
        .typescript,
        "function cast_promise(x: unknown) {\n    return x as Promise<number>;\n}\n",
        0,
    );
}

test "javascript anonymous function expression bound by const carries its binding name" {
    const source = "const f = function (x) {\n    return x * 2;\n};\n";
    var findings = try testing.analyze(assert_return_value, .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expectEqualStrings(
        "the function f returns an unasserted value",
        findings.message(0),
    );
}

test "adjacent assertion must mention a name the returned value reads" {
    const reported = [_]struct { Language, []const u8 }{
        .{ .zig, "fn f(x: u32, y: u32) u32 {\n    assert(y > 0);\n    return x * 2;\n}\n" },
        .{ .python, "def f(x, y):\n    assert y > 0\n    return x * 2\n" },
        .{ .rust, "fn f(x: u32, y: u32) -> u32 {\n    assert!(y > 0);\n    x * 2\n}\n" },
        .{
            .go,
            "package p\n\nfunc f(x, y int) int {\n\tassert(y > 0)\n\treturn x * 2\n}\n",
        },
        .{ .javascript, "function f(x, y) {\n    assert(y > 0);\n    return x * 2;\n}\n" },
        .{ .javascript, "const f = (x, y) => (assert(y > 0), x * 2);\n" },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }

    const quiet = [_]struct { Language, []const u8 }{
        .{ .zig, "fn f(x: u32, limit: u32) u32 {\n    assert(x < limit);\n    return x * 2;\n}\n" },
        .{ .python, "def f(x, limit):\n    assert x < limit\n    return x * 2\n" },
        .{ .rust, "fn f(x: u32, limit: u32) -> u32 {\n    assert!(x < limit);\n    x * 2\n}\n" },
        .{ .javascript, "function f(x, limit) {\n    assert(x < limit);\n    return x * 2;\n}\n" },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }
}

test "nested javascript ternary and plus string chains evaluate iteratively" {
    const source =
        "function f(a, b, x, y) {\n" ++
        "    return (a ? 'p' + x : (b ? 'q' + y : 'r')) + x;\n}\n";

    try expect_count(.javascript, source, 0);
}

test "rust and odin bool casts to integer are quiet" {
    const rust_quiet = [_][]const u8{
        "fn less(x: u32, y: u32) -> i32 {\n    (x < y) as i32\n}\n",
        "fn flag(ok: bool) -> u8 {\n    ok as u8\n}\n",
        "fn neg(ok: bool) -> u8 {\n    (!ok) as u8\n}\n",
        "fn both(a: bool, b: bool) -> u8 {\n    (a && b) as u8\n}\n",
        "fn local(x: u32, y: u32) -> u8 {\n    let ok = x < y;\n    ok as u8\n}\n",
    };

    for (rust_quiet) |source| {
        try expect_count(.rust, source, 0);
    }

    const odin_quiet = [_][]const u8{
        "package p\n\nless :: proc(x, y: int) -> int {\n\treturn cast(int)(x < y)\n}\n",
        "package p\n\nnon_nil :: proc(b: ^int) -> int {\n\treturn cast(int)(b != nil)\n}\n",
        "package p\n\nflag :: proc(ok: bool) -> int {\n\treturn cast(int)ok\n}\n",
        "package p\n\ncall_cmp :: proc(x, y: int) -> int {\n\treturn int(x < y)\n}\n",
        "package p\n\ncall_flag :: proc(ok: bool) -> int {\n\treturn int(ok)\n}\n",
    };

    for (odin_quiet) |source| {
        try expect_count(.odin, source, 0);
    }

    try expect_count(.rust, "fn add(x: u32, y: u32) -> i32 {\n    ((x < y) as i32) + 1\n}\n", 1);
    try expect_count(.rust, "fn narrow(x: u64) -> u32 {\n    x as u32\n}\n", 1);
}

test "zig @as @bitCast and @intFromPtr do not count as failing casts" {
    const quiet = [_][]const u8{
        "pub fn explicit(x: u8) u32 {\n    return @as(u32, x);\n}\n",
        "pub fn bound(x: u8) u32 {\n    const y = @as(u32, x);\n    return y;\n}\n",
        "pub fn bits(x: f32) u32 {\n    return @bitCast(x);\n}\n",
        "pub fn signed(x: u32) i32 {\n    return @bitCast(x);\n}\n",
        "pub fn address(pointer: *const u8) usize {\n    return @intFromPtr(pointer);\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.zig, source, 0);
    }

    const reported = [_][]const u8{
        "pub fn sum(x: u8) u32 {\n    return @as(u32, x + 1);\n}\n",
        "pub fn inner_cast(x: u64) u32 {\n    return @as(u32, @intCast(x));\n}\n",
        "pub fn bitcast_sum(x: u32, y: u32) i32 {\n    return @bitCast(x + y);\n}\n",
        "pub fn bitcast_add(x: f32) u32 {\n    return @bitCast(x) + 1;\n}\n",
        "pub fn ptr_add(pointer: *const u8) usize {\n    return @intFromPtr(pointer) + 1;\n}\n",
    };

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "operator or cast in receiver or callee is quiet while outer math reports" {
    const quiet = [_]struct { Language, []const u8 }{
        .{ .python, "def f(x: int) -> int:\n    return (x + 1).bit_length()\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    (x as u64).count_ones()\n}\n" },
        .{ .typescript, "function f(s: unknown) {\n    return (s as X).partial();\n}\n" },
        .{ .typescript, "function f(d: unknown) {\n    return (d as () => number)();\n}\n" },
        .{ .typescript, "function f(t: unknown) {\n    return (t as X).field;\n}\n" },
        .{ .zig, "pub fn read(p: Point) u32 {\n    return @as(Point, p).x;\n}\n" },
        .{
            .zig,
            "const Wide = packed struct { low: u16, high: u16 };\n" ++
                "pub fn halves(value: u32) u16 {\n    return @as(Wide, @bitCast(value)).high;\n}\n",
        },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }

    const reported = [_]struct { Language, []const u8 }{
        .{ .python, "def f(x: int) -> int:\n    return (x + 1).bit_length() + 1\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    (x as u64).count_ones() * 2\n}\n" },
        .{ .typescript, "function f(t: unknown) {\n    return (t as X).field * 2;\n}\n" },
        .{ .zig, "pub fn read(p: Point) u32 {\n    return @as(Point, p).x + 1;\n}\n" },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "typescript cast to non numeric type is skipped while numeric cast reports" {
    const quiet = [_][]const u8{
        "interface Z { kind: string }\n" ++
            "function unspelled(c: Map<string, unknown>, s: string) {\n" ++
            "    return c.get(s) as Z;\n}\n",
        "function f(result: unknown) {\n    return result as any;\n}\n",
        "const getter = (c: any, s: string) => c.get(s) as Z;\n",
        "function f(x: unknown) {\n    const z = x as Z;\n    return z;\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.typescript, source, 0);
    }

    const reported = [_][]const u8{
        "function f(x: unknown) {\n    return x as number;\n}\n",
        "type Count = number;\nfunction f(x: unknown) {\n    return x as Count;\n}\n",
        "function f(x: unknown) {\n    return <number>x;\n}\n",
    };

    for (reported) |source| {
        try expect_count(.typescript, source, 1);
    }
}

test "lambda return type spelled on bound variable is honored" {
    const quiet = [_]struct { Language, []const u8 }{
        .{
            .typescript,
            "const typed: (a: string, b: string) => string = (a, b) => a + b;\n",
        },
        .{
            .typescript,
            "type Joiner = (a: string, b: string) => string;\n" ++
                "const aliased: Joiner = (a, b) => a + b;\n",
        },
        .{
            .python,
            "from typing import Callable\njoin: Callable[[str, str], str] = lambda a, b: a + b\n",
        },
        .{
            .python,
            "from typing import Callable as Fn\n" ++
                "join: Fn[[str, str], str] = lambda a, b: a + b\n",
        },
        .{
            .python,
            "from typing import Callable\nJoiner = Callable[[str, str], str]\n" ++
                "join: Joiner = lambda a, b: a + b\n",
        },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }

    try expect_count(
        .typescript,
        "const typed: (a: number, b: number) => number = (a, b) => a + b;\n",
        1,
    );
    try expect_count(
        .typescript,
        "const typed: (x: number) => Promise<number> = async (x) => x * 2;\n",
        1,
    );
    try expect_count(
        .python,
        "from typing import Callable\nadd: Callable[[int, int], int] = lambda a, b: a + b\n",
        1,
    );
}

test "assertion ending block above does not pass return outside javascript" {
    const reported = [_]struct { Language, []const u8 }{
        .{
            .zig,
            "fn f(c: bool, a: u32, b: u32) u32 {\n    if (c) { assert(b < 10); }\n" ++
                "    return a + b;\n}\n",
        },
        .{
            .zig,
            "fn f(c: bool, a: u32, b: u32) u32 {\n    if (c) assert(b < 10);\n" ++
                "    return a + b;\n}\n",
        },
        .{
            .zig,
            "fn f(xs: []const u32, a: u32) u32 {\n" ++
                "    for (xs) |x| { assert(x < 10); }\n    return a * 2;\n}\n",
        },
        .{
            .go,
            "package p\n\nfunc f(c bool, a, b int) int {\n\tif c {\n\t\tassert(b < 10)\n\t}\n" ++
                "\treturn a + b\n}\n",
        },
        .{
            .odin,
            "package p\n\nf :: proc(c: bool, a, b: int) -> int {\n\tif c {\n" ++
                "\t\tassert(b < 10)\n\t}\n\treturn a + b\n}\n",
        },
        .{
            .rust,
            "fn f(c: bool, a: u32, b: u32) -> u32 {\n    if c { assert!(b < 10); }\n" ++
                "    a + b\n}\n",
        },
        .{
            .rust,
            "fn f(x: Option<u32>) -> u32 {\n    let Some(t) = x else { unreachable!() };\n" ++
                "    t * 2\n}\n",
        },
        .{
            .python,
            "def f(c, a, b):\n    if c:\n        assert b < 10\n    return a + b\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "zig catch unreachable and orelse unreachable declarations are not assertions" {
    const catch_declaration =
        "fn f(a: u32) u32 {\n    const t: u32 = parse(a) catch unreachable;\n" ++
        "    return t * 2;\n}\n";

    const orelse_declaration =
        "fn f(a: ?u32) u32 {\n    const t = a orelse unreachable;\n" ++
        "    return t * 2;\n}\n";

    try expect_count(.zig, catch_declaration, 1);
    try expect_count(.zig, orelse_declaration, 1);
}

test "assertion made before the returned name was computed does not pass it" {
    const reported = [_]struct { Language, []const u8 }{
        .{
            .python,
            "def f(n: int) -> int:\n    assert n < 10\n    n = n * 2\n" ++
                "    print(n)\n    return n\n",
        },
        .{
            .zig,
            "fn f(x: u32) u32 {\n    var y: u32 = 0;\n    assert(y < 10);\n" ++
                "    y = x * 2;\n    std.debug.print(\"{d}\\n\", .{y});\n    return y;\n}\n",
        },
        .{
            .go,
            "package p\n\nfunc f(x int) int {\n\ty := 0\n\tassert(y < 10)\n" ++
                "\ty = x * 2\n\tlog(y)\n\treturn y\n}\n",
        },
        .{
            .rust,
            "fn f(x: u32) -> u32 {\n    let mut y = 0;\n    assert!(y < 10);\n" ++
                "    y = x * 2;\n    log(y);\n    y\n}\n",
        },
        .{
            .javascript,
            "function f(x) {\n    let y = 0;\n    assert(y < 10);\n" ++
                "    y = x * 2;\n    log(y);\n    return y;\n}\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }

    try expect_count(
        .zig,
        "fn f(x: u32) u32 {\n    var y: u32 = 0;\n    y = x * 2;\n" ++
            "    assert(y < 10);\n    std.debug.print(\"{d}\\n\", .{y});\n    return y;\n}\n",
        0,
    );
}

test "zig @truncate of hash64 or hash32 method calls is quiet" {
    const quiet = [_][]const u8{
        "pub fn hash32(key: Key) u32 {\n    return @truncate(key.hash64());\n}\n",
        "pub fn hash32(key: Key, ip: *Pool) u32 {\n    return @truncate(key.hash64(ip));\n}\n",
        "pub fn low(key: Key) u16 {\n    return @truncate(key.hash32());\n}\n",
        "pub fn bound(key: Key) u32 {\n    const h = key.hash64();\n    return @truncate(h);\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.zig, source, 0);
    }

    try expect_count(
        .zig,
        "pub fn plain(key: Key) u32 {\n    return @truncate(key.value());\n}\n",
        1,
    );
}

test "operator on a cast or conversion of a literal is quiet" {
    const quiet = [_]struct { Language, []const u8 }{
        .{ .odin, "package p\n\nf :: proc() -> u32 {\n\treturn u32(1) << 8\n}\n" },
        .{ .odin, "package p\n\nf :: proc() -> u32 {\n\treturn (u32(4) & 0x1F) << 16\n}\n" },
        .{ .zig, "fn f() u32 {\n    return @as(u32, 1) << 8;\n}\n" },
        .{ .go, "package p\n\nfunc f() uint32 {\n\treturn uint32(1) << 8\n}\n" },
        .{ .rust, "fn f() -> u32 {\n    (1 as u32) << 8\n}\n" },
        .{ .python, "def f() -> int:\n    return int(1) << 8\n" },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }

    const reported = [_]struct { Language, []const u8 }{
        .{ .odin, "package p\n\nf :: proc(x: u32) -> u32 {\n\treturn u32(x) << 8\n}\n" },
        .{ .zig, "fn f(x: u32) u32 {\n    return @as(u32, x) << 8;\n}\n" },
        .{ .go, "package p\n\nfunc f(x uint32) uint32 {\n\treturn uint32(x) << 8\n}\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    (x as u32) << 8\n}\n" },
        .{ .python, "def f(x: int) -> int:\n    return int(x) << 8\n" },
        .{ .odin, "package p\n\nf :: proc() -> u32 {\n\treturn foo(1) << 8\n}\n" },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "plus on string annotated parameters is string concatenation" {
    try expect_count(.python, "def join(a: str, b: str):\n    return a + b\n", 0);
    try expect_count(.python, "def join(a: str, b: str):\n    s = a + b\n    return s\n", 0);
    try expect_count(
        .typescript,
        "export function join2(a: string, b: string) {\n    return a + b;\n}\n",
        0,
    );
    try expect_count(.typescript, "const join = (a: string, b: string) => a + b;\n", 0);
    try expect_count(.python, "def add(a: int, b: int):\n    return a + b\n", 1);
    try expect_count(.python, "def sizes(a: str, b: str):\n    return len(a) + len(b)\n", 1);
    try expect_count(
        .typescript,
        "function sizes(a: string, b: string) {\n    return a.length + b.length;\n}\n",
        1,
    );
}

test "odin hashes built with xor rotations or multiplicative shift are quiet" {
    const quiet = [_][]const u8{
        "package p\n\nfnv32a :: proc(data: []byte) -> u32 {\n\th: u32 = 0x811c9dc5\n" ++
            "\tfor b in data {\n\t\th = (h ~ u32(b)) * 0x01000193\n\t}\n\treturn h\n}\n",
        "package p\n\nmix :: proc(key: u64, shift: u64) -> u64 {\n" ++
            "\treturn (key * 0x9E3779B97F4A7C15) >> shift\n}\n",
        "package p\n\njenkins :: proc(data: []byte) -> u32 {\n\thash: u32 = 0\n" ++
            "\tfor b in data {\n\t\thash += u32(b)\n\t\thash += hash << 10\n" ++
            "\t\thash ~= hash >> 6\n\t}\n\thash += hash << 15\n\treturn hash\n}\n",
        "package p\n\nrot :: proc(x: u32) -> u32 {\n\treturn bits.rotate_left32(x, 7)\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.odin, source, 0);
    }

    const reported = [_][]const u8{
        "package p\n\ndouble :: proc(x: u32) -> u32 {\n\treturn x * 2\n}\n",
        "package p\n\nmasked :: proc(h: u32, m: u32) -> u32 {\n\treturn (h ~ 1) & m\n}\n",
        "package p\n\nmodded :: proc(h: u32) -> u32 {\n\treturn (h ~ 1) % 100\n}\n",
        "package p\n\noverwritten :: proc(a, b, x: u32) -> u32 {\n" ++
            "\th := a ~ b\n\th = x * 2\n\treturn h\n}\n",
    };

    for (reported) |source| {
        try expect_count(.odin, source, 1);
    }
}

test "go and odin file-declared numeric conversions and parenthesized go casts report" {
    const go_named = "package p\n\ntype Count int32\ntype Alias = int32\n\n" ++
        "func viaNamed(x int64) Count { return Count(x) }\n" ++
        "func viaAlias(x int64) Alias { return Alias(x) }\n" ++
        "func viaBuiltinToNamed(x int64) Count { return Count(int32(x)) }\n" ++
        "func viaParen(x int64) int32 { return (int32)(x) }\n" ++
        "func viaParenNamed(x int64) Count { return (Count)(x) }\n" ++
        "func viaParenLiteral() int32 { return (int32)(5) }\n";

    const odin_named = "package p\n\nCount :: distinct i32\nAlias :: i32\n\n" ++
        "via_call :: proc(x: i64) -> Count {\n\treturn Count(x)\n}\n\n" ++
        "alias_call :: proc(x: i64) -> Alias {\n\treturn Alias(x)\n}\n\n" ++
        "literal_call :: proc() -> Count {\n\treturn Count(5)\n}\n";

    try expect_count(.go, go_named, 5);
    try expect_count(.odin, odin_named, 2);
}

test "TIGER-1400 a call is a conversion only where its name is a numeric type" {
    const go =
        \\package p
        \\
        \\type Count int32
        \\type Holder struct { Count func(int64) int32; int32 func(int64) int64 }
        \\type Link *int32
        \\type Word string
        \\
        \\func shadowed(Count func(int64) int32, x int64) int32 { return Count(x) }
        \\func grouped(Count func(int64) int32, x int64) int32 { return (Count)(x + 1) }
        \\func basic(int32 func(int64) int64, x int64) int64 { return int32(x) }
        \\func member(held Holder, x int64) int32 { return held.Count(x + 1) }
        \\func plain_member(held Holder, x int64) int64 { return held.int32(x + 1) }
        \\func literal() Count { return Count(1) << 8 }
        \\func nested() int32 { return int32(Count(4)) }
        \\func word(x []byte) Word { return Word(x) }
        \\func link(x *int32) Link { return Link(x) }
        \\func generic[Count any](x Count) Count { return Count(x) }
        \\
        \\func local(x int64) int32 {
        \\    Count := func(v int64) int32 { return 0 }
        \\
        \\    return Count(x)
        \\}
        \\
        \\func written(Count func(int64) int32, x int64) (n int32) {
        \\    n = Count(x)
        \\
        \\    return n
        \\}
        \\
        \\func bounded(n int64) Count {
        \\    for i := range n {
        \\        if i > 3 { return Count(i) }
        \\    }
        \\
        \\    return 0
        \\}
        \\
        \\func result(x int64) string {
        \\    type int32 = string
        \\
        \\    held := int32("a")
        \\    return held
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\Count :: distinct i32
        \\Hash :: distinct u32
        \\Holder :: struct { Count: proc(x: i64) -> i32, i32: proc(x: i64) -> i64 }
        \\Maybe :: union($T: typeid) { T, string }
        \\PRIME :: Hash(0x9E3779B1)
        \\
        \\shadowed :: proc(Count: proc(x: i64) -> i32, x: i64) -> i32 { return Count(x) }
        \\grouped :: proc(Count: proc(x: i64) -> i32, x: i64) -> i32 { return (Count)(x + 1) }
        \\basic :: proc(i32: proc(x: i64) -> i64, x: i64) -> i64 { return i32(x) }
        \\member :: proc(held: Holder, x: i64) -> i32 { return held.Count(x + 1) }
        \\plain_member :: proc(held: Holder, x: i64) -> i64 { return held.i32(x + 1) }
        \\deep_member :: proc(held: [2]Holder, x: i64) -> i64 { return held[0].i32(x + 1) }
        \\literal :: proc() -> Count { return Count(1) << 8 }
        \\optional :: proc(x: i64) -> Maybe(Count) { return Count(x) }
        \\outside :: proc(x: i64) -> Outside(Count) { return Count(x) }
        \\offset :: proc() -> int { return -size_of(Count) }
        \\pointer :: proc(x: ^int) -> rawptr { return rawptr(x) }
        \\word :: proc(x: []byte) -> string { return string(x) }
        \\generic :: proc($Count: typeid, x: i64) -> Count { return Count(x) }
        \\mixed :: proc(a: u32) -> Hash { return Hash(a * 0x9E3779B1) >> 15 }
        \\primed :: proc(a: Hash) -> Hash { return (a * PRIME) >> 15 }
        \\
        \\folded :: proc(seed, x: Hash) -> Hash {
        \\    h := seed ~ x
        \\    h = Hash(h)
        \\
        \\    return h
        \\}
        \\
        \\local :: proc(x: i64) -> i32 {
        \\    Count :: proc(x: i64) -> i32 { return 0 }
        \\
        \\    return Count(x)
        \\}
        \\
        \\written :: proc(Count: proc(x: i64) -> i32, x: i64) -> (n: i32) {
        \\    n = Count(x)
        \\
        \\    return n
        \\}
        \\
        \\bounded :: proc(n: i64) -> Count {
        \\    for i in 0 ..< n {
        \\        if i > 3 { return Count(i) }
        \\    }
        \\
        \\    return 0
        \\}
        \\
    ;

    try testing.expect_quiet(assert_return_value, .go, go);
    try testing.expect_quiet(assert_return_value, .odin, odin);
}

test "TIGER-1400 a conversion to a numeric type of any scope reports" {
    const go =
        \\package p
        \\
        \\type Later Early
        \\type Early int32
        \\type Box[T any] int32
        \\
        \\func later(x int64) Later { return Later(x) }
        \\func results(x int64) (Later, bool) { return (Later)(x), x > 3 }
        \\func box(x Box[int]) Box[int] { return x + 1 }
        \\func value(int32 int64) int64 { return int64(int32) }
        \\
        \\func local(x int64) int32 {
        \\    type Tiny int32
        \\
        \\    return int32(Tiny(x))
        \\}
        \\
        \\func after(x int64) int32 {
        \\    { Early := func(v int64) int32 { return 0 }; _ = Early }
        \\
        \\    return int32(Early(x))
        \\}
        \\
        \\func small(x int64) byte { return byte(x) }
        \\
    ;

    const odin =
        \\package p
        \\
        \\Later :: Early
        \\Early :: distinct i32
        \\
        \\later :: proc(x: i64) -> Later { return Later(x) }
        \\results :: proc(x: i64) -> (Later, bool) { return (Later)(x), x > 3 }
        \\optional :: proc(x: i64) -> Maybe(Early) { return Early(x) }
        \\value :: proc(i32: i64) -> i64 { return i64(i32) }
        \\
        \\local :: proc(x: i64) -> i32 {
        \\    Tiny :: distinct i32
        \\
        \\    return i32(Tiny(x))
        \\}
        \\
        \\defaulted :: proc(x: i64) -> (n: Early = 1, m := 2) {
        \\    m = int(x)
        \\
        \\    return
        \\}
        \\
        \\Optional :: Maybe(Early)
        \\
        \\nested :: proc(x: i64) -> Maybe(Maybe(Early)) { return Early(x) }
        \\named :: proc(x: i64) -> Maybe(Optional) { return Early(x) }
        \\small :: proc(x: int) -> byte { return byte(x) }
        \\
    ;

    try testing.expect_anchors(assert_return_value, .go, go, &.{
        .{ 7, 29 },
        .{ 8, 39 },
        .{ 9, 33 },
        .{ 10, 33 },
        .{ 15, 5 },
        .{ 21, 5 },
        .{ 24, 28 },
    });
    try testing.expect_anchors(assert_return_value, .odin, odin, &.{
        .{ 6, 34 },
        .{ 7, 44 },
        .{ 8, 44 },
        .{ 9, 34 },
        .{ 14, 5 },
        .{ 20, 5 },
        .{ 25, 49 },
        .{ 26, 44 },
        .{ 27, 33 },
    });
}

test "TIGER-1400 each value of a returned list has the type of its own result" {
    const go =
        \\package p
        \\
        \\type Count int32
        \\type Word string
        \\
        \\func quiet_bare(x, y Word) (a Word) { a = x + y; return }
        \\func quiet_grouped(x, y Word) (Word) { return x + y }
        \\func quiet_named(x, y Word) (a, b Word) { return x + y, y }
        \\func quiet_plain(x, y Word) (Word, bool) { return x + y, true }
        \\func quiet_single(x, y Word) Word { return x + y }
        \\
        \\func bare(x, y Count) (a Count) { a = x + y; return }
        \\func grouped(x, y Count) (Count) { return x + y }
        \\func later(x, y Count) (a Word, b Count) { return "", x + y }
        \\func named(x, y Count) (a, b Count) { return x + y, y }
        \\func plain(x, y Count) (Word, Count) { return "", x + y }
        \\func single(x, y Count) Count { return x + y }
        \\
    ;

    const odin =
        \\package p
        \\
        \\Count :: distinct i32
        \\Pair :: distinct [2]int
        \\
        \\quiet_bare :: proc(x, y: Pair) -> (a: Pair) { a = x + y; return }
        \\quiet_default :: proc(x, y: Pair) -> (a: Pair = {}) { return x + y }
        \\quiet_inferred :: proc(x: ^Pair) -> (a := true) { return len(x) == 2 }
        \\quiet_named :: proc(x, y: Pair) -> (a, b: Pair) { return x + y, y }
        \\quiet_plain :: proc(x, y: Pair) -> (Pair, bool) { return x + y, true }
        \\quiet_single :: proc(x, y: Pair) -> Pair { return x + y }
        \\
        \\bare :: proc(x, y: Count) -> (a: Count) { a = x + y; return }
        \\default :: proc(x, y: Count) -> (a: Count = 1) { return x + y }
        \\inferred :: proc(x, y: int) -> (a := 1) { return x + y }
        \\later :: proc(x, y: Count) -> (a: Pair, b: Count) { return Pair{}, x + y }
        \\named :: proc(x, y: Count) -> (a, b: Count) { return x + y, y }
        \\plain :: proc(x, y: Count) -> (Pair, Count) { return Pair{}, x + y }
        \\single :: proc(x, y: Count) -> Count { return x + y }
        \\
    ;

    try testing.expect_anchors(assert_return_value, .go, go, &.{
        .{ 12, 46 },
        .{ 13, 36 },
        .{ 14, 44 },
        .{ 15, 39 },
        .{ 16, 40 },
        .{ 17, 33 },
    });

    try testing.expect_anchors(assert_return_value, .odin, odin, &.{
        .{ 13, 54 },
        .{ 14, 50 },
        .{ 15, 43 },
        .{ 16, 53 },
        .{ 17, 47 },
        .{ 18, 47 },
        .{ 19, 40 },
    });
}

test "TIGER-1400 an odin number is a number through the builtin package too" {
    const source =
        \\package p
        \\
        \\import "base:builtin"
        \\import base `base:builtin`
        \\import "core:c"
        \\
        \\int :: builtin.i32
        \\real :: base.f32
        \\Handle :: distinct builtin.u32
        \\flag :: builtin.bool
        \\Held :: struct { i32: proc(x: i64) -> builtin.i32 }
        \\
        \\aliased :: proc(x: i64) -> int { return int(x) }
        \\renamed :: proc(x: i64) -> real { return real(x) }
        \\declared :: proc(x: i64) -> Handle { return Handle(x) }
        \\spelled :: proc(x: i64) -> builtin.i32 { return builtin.i32(x) }
        \\product :: proc(a, b: int) -> int { return a * b }
        \\boolean :: proc(x: bool) -> flag { return flag(x) }
        \\outside :: proc(x: i64) -> c.int { return c.int(x) }
        \\member :: proc(held: Held, x: i64) -> builtin.i32 { return held.i32(x) }
        \\
    ;

    try testing.expect_anchors(assert_return_value, .odin, source, &.{
        .{ 13, 34 },
        .{ 14, 35 },
        .{ 15, 38 },
        .{ 16, 42 },
        .{ 17, 37 },
    });
}

test "TIGER-1400 a numeric type behind more declarations than the bound is no number" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 4, 12, 40, 200 }) |count| {
        const go = try testing.source_in_steps(gpa, count, go_steps);
        defer gpa.free(go);

        const odin = try testing.source_in_steps(gpa, count, odin_steps);
        defer gpa.free(odin);

        const row_count: u32 = if (count < 15) 1 else 0;

        try expect_count(.go, go, row_count);
        try expect_count(.odin, odin, row_count);
    }
}

test "TIGER-1400 the conversions of a go file take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS026",
        .count = 500,
        .language = .go,
        .path = "conversions.go",
        .source_of = go_conversions,
    });
}

test "TIGER-1400 the conversions of an odin file take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS026",
        .count = 500,
        .language = .odin,
        .path = "conversions.odin",
        .source_of = odin_conversions,
    });
}

test "TIGER-1402 a numeric return alias four deep is read" {
    const reported = [_]struct { Language, []const u8 }{
        .{
            .go,
            "package p\n\ntype A1 = int\ntype A2 = A1\ntype A3 = A2\ntype A4 = A3\n\n" ++
                "func f(x A4) A4 {\n\treturn x * 2\n}\n",
        },
        .{ .go, "package p\n\ntype Count int\n\nfunc f(x Count) Count {\n\treturn x * 2\n}\n" },
        .{
            .odin,
            "package p\n\nA1 :: int\nA2 :: A1\nA3 :: distinct A2\nA4 :: A3\n\n" ++
                "f :: proc(x: A4) -> A4 {\n\treturn x * 2\n}\n",
        },
        .{
            .rust,
            "type A1 = u32;\ntype A2 = A1;\npub type A3 = A2;\ntype A4 = A3;\n" ++
                "fn f(x: A4) -> A4 {\n    x * 2\n}\n",
        },
        .{
            .zig,
            "const A1 = u32;\nconst A2 = A1;\nconst A3 = A2;\nconst A4 = A3;\n" ++
                "fn f(x: A4) A4 {\n    return x * 2;\n}\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }

    const quiet = [_]struct { Language, []const u8 }{
        .{ .go, "package p\n\ntype Name = string\n\nfunc f(x Name) Name {\n\treturn x + x\n}\n" },
        .{ .rust, "type Name = String;\nfn f(x: Name, y: &str) -> Name {\n    x + y\n}\n" },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }
}

test "TIGER-1448 the declaration in scope decides whether a cast operand is boolean" {
    const reported = [_]struct { Language, []const u8 }{
        .{
            .rust,
            "fn f(ok: bool) -> u8 {\n    let ok = if ok { 7u16 } else { 300u16 };\n" ++
                "    ok as u8\n}\n",
        },
        .{
            .rust,
            "fn f(a: u32, b: u32) -> u8 {\n    let n = if a < b { b - a } else { a - b };\n" ++
                "    n as u8\n}\n",
        },
        .{
            .rust,
            "fn f(x: u32, y: u32) -> u8 {\n    let flag = x < y;\n" ++
                "    let total = flag as u32 + x;\n    let flag = total * 3;\n    flag as u8\n}\n",
        },
        .{ .rust, "fn f(x: u32, y: u32) -> i32 {\n    (x < y) as i32 + 1\n}\n" },
        .{ .rust, "fn f(x: u32, y: u32) -> i32 {\n    1 + (x < y) as i32\n}\n" },
        .{ .rust, "fn f(mask: i32) -> u8 {\n    !mask as u8\n}\n" },
        .{
            .odin,
            "package p\n\nf :: proc(ok: bool) -> u8 {\n\tok := 300 if ok else 7\n" ++
                "\treturn cast(u8)ok\n}\n",
        },
        .{ .odin, "package p\n\nf :: proc(x, y: int) -> int {\n\treturn int(x < y) + 1\n}\n" },
        .{
            .odin,
            "package p\n\nf :: proc(x: int) -> u8 {\n\tif ok := x > 3; ok {\n" ++
                "\t\tok := x * 300\n\t\treturn u8(ok)\n\t}\n\treturn 0\n}\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }

    const quiet = [_]struct { Language, []const u8 }{
        .{ .rust, "fn f(ok: u32) -> u8 {\n    let ok = ok > 3;\n    ok as u8\n}\n" },
        .{ .rust, "fn f(x: u32, y: u32) -> u64 {\n    ((x < y) as u8) as u64\n}\n" },
        .{ .rust, "fn f(a: bool, b: bool) -> u8 {\n    (a ^ b) as u8\n}\n" },
        .{ .rust, "fn f(held: Option<u32>) -> u8 {\n    matches!(held, Some(3)) as u8\n}\n" },
        .{
            .rust,
            "type Flag = bool;\nfn f(a: Flag, x: u32) -> u8 {\n" ++
                "    let ok = if x > 3 { a } else { x == 1 };\n    ok as u8\n}\n",
        },
        .{
            .odin,
            "package p\n\nf :: proc(ok: int) -> u8 {\n\tok := ok > 3\n\treturn cast(u8)ok\n}\n",
        },
        .{ .odin, "package p\n\nf :: proc(a, b: bool) -> u8 {\n\treturn u8(a ~ b)\n}\n" },
        .{
            .odin,
            "package p\n\nFlag :: distinct b32\n\nf :: proc(a: Flag) -> int {\n" ++
                "\treturn int(a)\n}\n",
        },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }
}

test "TIGER-1754 a computed name inside a rust ok or some reports as the bare name" {
    const reported = [_][]const u8{
        "fn f(zeros: usize, slot: usize) -> Option<usize> {\n" ++
            "    let held = (zeros + slot) % 64;\n    Some(held)\n}\n",
        "fn f(x: u32) -> Result<u32, Error> {\n    let total = x * 2;\n    Ok(total)\n}\n",
        "fn f(x: u32) -> Result<u32, Error> {\n    let total = x * 2;\n    return Ok(total);\n}\n",
        "fn f(x: u32) -> Result<u32, Error> {\n    let mut total = x;\n    total += 2;\n" ++
            "    Ok::<u32, Error>(total)\n}\n",
        "fn f(x: u32) -> Result<Option<u32>, Error> {\n    let total = x * 2;\n" ++
            "    Ok(Some(total))\n}\n",
    };

    for (reported) |source| {
        try expect_count(.rust, source, 1);
    }

    const quiet = [_][]const u8{
        "fn f(x: u32) -> Option<u32> {\n    Some(x)\n}\n",
        "fn f(x: u32) -> Option<u32> {\n    let total = read(x);\n    Some(total)\n}\n",
        "fn f(x: u32) -> Option<u32> {\n    let total = x * 2;\n    assert!(total > x);\n" ++
            "    Some(total)\n}\n",
        "fn f(x: u32) -> Option<Row> {\n    let total = x * 2;\n    Some(row(total))\n}\n",
        "fn f(x: u32) -> Option<u32> {\n    let total = x * 2;\n    log(total);\n" ++
            "    let total = read(x);\n    Some(total)\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.rust, source, 0);
    }
}

test "TIGER-1759 a rust closure whose body is a struct or variant literal is quiet" {
    const quiet = [_][]const u8{
        "fn f(depth: usize) {\n" ++
            "    let make = |cause| Obligation { cause, depth: depth + 1 };\n    make(1);\n}\n",
        "fn f(depth: u32) {\n    let make = |left: u32| Pair { left, right: depth * 2 };\n" ++
            "    make(1);\n}\n",
        "fn f() {\n    let make = |side: u32| Shape::Square { side: side + 1 };\n    make(1);\n}\n",
        "fn f() {\n    let make = |side: u32| (Square { side: side + 1 });\n    make(1);\n}\n",
        "fn f() {\n    let make = |x: u32| Row::<u32> { x: x * 2, ..Row::new() };\n" ++
            "    make(1);\n}\n",
        "fn f() {\n    let make = |x: u32| Some(Square { side: x + 1 });\n    make(1);\n}\n",
        "fn f() {\n    let make = |x: u32| {\n        let held = Square { side: x + 1 };\n" ++
            "        Some(held)\n    };\n    make(1);\n}\n",
        "fn f() {\n    let make = |x: u32| vec![x + 1];\n    make(1);\n}\n",
        "fn f() {\n    let text = |x: u32| format!(\"{}\", x + 1);\n    text(1);\n}\n",
    };

    for (quiet) |source| {
        try expect_count(.rust, source, 0);
    }

    const reported = [_][]const u8{
        "fn f() {\n    let twice = |x: u32| x * 2;\n    twice(1);\n}\n",
        "fn f() {\n    let side = |x: u32| (Square { side: x }).side * 2;\n    side(1);\n}\n",
        "fn f() {\n    let more = |x: u32| if x > LIMIT { x } else { x } + x * 2;\n" ++
            "    more(1);\n}\n",
    };

    for (reported) |source| {
        try expect_count(.rust, source, 1);
    }
}

test "TIGER-1759 an operator inside a literal receiver or a macro computes no returned value" {
    const quiet = [_]struct { Language, []const u8 }{
        .{ .rust, "fn f(x: u32) -> u32 {\n    Square { side: x + 1 }.area()\n}\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    return Square { side: x + 1 }.side;\n}\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    return read!(TABLE, (x + 1) as usize);\n}\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    let held = max![x + 1, 3];\n    held\n}\n" },
        .{ .go, "package p\n\nfunc f(x int) int {\n\treturn Square{side: x + 1}.area()\n}\n" },
        .{ .python, "def f(x: int) -> int:\n    return {\"a\": x + 1}[\"a\"]\n" },
        .{ .python, "def f(x: int) -> int:\n    held = [x + 1].pop()\n    return held\n" },
        .{ .zig, "fn f(x: u32) u32 {\n    return (Square{ .side = x + 1 }).side;\n}\n" },
        .{
            .odin,
            "package p\n\nf :: proc(x: int) -> int {\n\treturn Square{side = x + 1}.side\n}\n",
        },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }

    const reported = [_]struct { Language, []const u8 }{
        .{ .rust, "fn f(x: f64) -> f64 {\n    return x * read!(TABLE, (x + 1.0) as usize);\n}\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    return if x > LIMIT { x * 2 } else { 3 };\n}\n" },
        .{ .rust, "fn f(x: u32) -> u32 {\n    return !flag & (x + 1);\n}\n" },
        .{ .go, "package p\n\nfunc f(x int) int {\n\treturn x * Square{side: x}.area()\n}\n" },
        .{ .go, "package p\n\nfunc f(x int64) int32 {\n\treturn (int32)(x + 1)\n}\n" },
        .{ .python, "def f(x: int) -> int:\n    return x * [x, 1].pop()\n" },
        .{ .zig, "fn f(x: u32) u32 {\n    return x * (Square{ .side = x }).side;\n}\n" },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "a member of a rust struct literal is the same operand with and without parentheses" {
    const literals = [_][2][]const u8{
        .{ "Square { side: x }", ".side" },
        .{ "Square { side: x }", ".area()" },
        .{ "Square { side: x }", ".sides[0]" },
        .{ "Square { side: 1 }", ".get()?" },
        .{ "Pair { 0: x, 1: 2 }", ".0" },
        .{ "Square { side: x, ..held }", ".side" },
        .{ "Outer { inner: Square { side: x } }", ".inner.side" },
        .{ "geo::Square::<u32> { side: x }", ".side" },
    };

    const uses = [_][2][]const u8{
        .{ "", " * 2" },
        .{ "", " as u64" },
        .{ "", " << 2" },
        .{ "4 - ", " % 3" },
        .{ "Some(", " - 1)" },
    };

    inline for (literals) |parts| {
        inline for (uses) |use| {
            inline for (.{ parts[0], "(" ++ parts[0] ++ ")" }) |literal| {
                const value = use[0] ++ literal ++ parts[1] ++ use[1];

                errdefer std.debug.print("{s}\n", .{value});

                try expect_count(.rust, "fn f(x: u32) -> u64 {\n    " ++ value ++ "\n}\n", 1);

                try expect_count(
                    .rust,
                    "fn f(x: u32) -> u64 {\n    return " ++ value ++
                        ";\n}\n",
                    1,
                );

                try expect_count(
                    .rust,
                    "fn f() {\n    let g = |x: u32| " ++ value ++
                        ";\n    g(1);\n}\n",
                    1,
                );
            }
        }
    }
}

test "a rust struct literal computes nothing in its fields, a comparison, or a statement" {
    const values = [_][]const u8{
        "Square { side: x }.side",
        "Square { side: x + 1 }.side",
        "Square { side: x + 1 }.area()",
        "Square { side: x } * 2",
        "Square { side: x } as u64",
        "Square { side: x }.is_ready as u64",
        "(Square { side: x }).is_ready as u64",
        "Square { side: x }.side * 2 == 4",
        "geo::Square::<u32> { side: x }.side * 2 < 4",
        "if (Square { side: x }.side * 2) > 4 { 1 } else { 2 }",
        "match (Square { side: x }.side % 2) { 0 => 1, _ => 2 }",
        "{ Square { side: x }; -1 }",
        "{ if x > 3 { log(x); } -1 }",
    };

    inline for (values) |value| {
        errdefer std.debug.print("{s}\n", .{value});

        try expect_count(
            .rust,
            "struct Square {\n    side: u32,\n    is_ready: bool,\n}\n\n" ++
                "fn f(x: u32) -> u64 {\n    return " ++ value ++ ";\n}\n",
            0,
        );
    }
}

test "TIGER-1762 a cast of a boolean field, element, or result is quiet" {
    const quiet = [_]struct { Language, []const u8 }{
        .{
            .rust,
            "struct Held {\n    ok: bool,\n    inner: Inner,\n}\nstruct Inner(u32, bool);\n" ++
                "impl Held {\n    fn a(&self) -> u8 {\n        self.ok as u8\n    }\n" ++
                "    fn b(&self) -> u8 {\n        self.inner.1 as u8\n    }\n}\n" ++
                "fn c(held: &[Held]) -> u8 {\n    held[0].ok as u8\n}\n" ++
                "fn d(held: &Held) -> u8 {\n    let ok = held.ok;\n    ok as u8\n}\n",
        },
        .{
            .rust,
            "fn even(x: u32) -> bool {\n    x % 2 == 0\n}\nfn f(x: u32) -> u8 {\n" ++
                "    even(x) as u8\n}\nfn g(flags: &Vec<bool>) -> u8 {\n    flags[0] as u8\n}\n",
        },
        .{
            .odin,
            "package p\n\nHeld :: struct { ok: bool, inner: Inner }\n" ++
                "Inner :: struct { set: b32 }\n\n" ++
                "a :: proc(held: ^Held) -> u8 {\n\treturn cast(u8)held.ok\n}\n" ++
                "b :: proc(held: []Held) -> u8 {\n\treturn u8(held[0].inner.set)\n}\n" ++
                "c :: proc(flags: [4]bool) -> u8 {\n\treturn u8(flags[0])\n}\n",
        },
        .{
            .odin,
            "package p\n\neven :: proc(x: int) -> bool {\n\treturn x % 2 == 0\n}\n\n" ++
                "f :: proc(x: int) -> u8 {\n\treturn u8(even(x))\n}\n",
        },
    };

    for (quiet) |held| {
        try expect_count(held[0], held[1], 0);
    }

    const reported = [_]struct { Language, []const u8 }{
        .{
            .rust,
            "struct Held {\n    ok: bool,\n    count: u32,\n}\nimpl Held {\n" ++
                "    fn f(&self) -> u8 {\n        self.count as u8\n    }\n}\n",
        },
        .{
            .rust,
            "struct Held {\n    ok: bool,\n}\nstruct Other {\n    ok: u32,\n}\n" ++
                "fn f(held: &Other) -> u8 {\n    held.ok as u8\n}\n",
        },
        .{ .rust, "fn f(held: &Remote) -> u8 {\n    held.ok as u8\n}\n" },
        .{
            .odin,
            "package p\n\nHeld :: struct { ok: bool, count: int }\n\n" ++
                "f :: proc(held: ^Held) -> u8 {\n\treturn cast(u8)held.count\n}\n",
        },
    };

    for (reported) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "TIGER-1898 a function literal in a returned go list skips only its own slot" {
    const source =
        \\package p
        \\
        \\func assert(ok bool) {}
        \\func first(x, y int) (func(), int)        { return func() {}, x + y }
        \\func forwarded(x, y int) (func(), int)    { return func() {}, x }
        \\func last(x, y int) (int, func() int)     { return x + y, func() int { return 1 } }
        \\func fallible(x, y int) (func(), error)   { return func() {}, nil }
        \\func single(x int) func()                 { return func() { println(x + 1) } }
        \\func three(x, y int) (func(), int, error) { return func() {}, x + y, nil }
        \\func checked(x int) (func(int) int, int) {
        \\    assert(x > 0)
        \\    return func(y int) int { return y * 2 }, x * 2
        \\}
        \\
    ;

    try testing.expect_anchors(assert_return_value, .go, source, &.{ .{ 4, 45 }, .{ 6, 45 } });
}

test "TIGER-1898 a literal in a returned odin list skips only its own slot" {
    const source =
        \\package p
        \\
        \\Pair :: struct { a, b: i32 }
        \\Kind :: enum { One, Two }
        \\
        \\a :: proc(x, y: i32) -> (Pair, i32) { return {}, x + y }
        \\b :: proc(x, y: i32) -> (Pair, i32) { return {x + y, 1}, x }
        \\c :: proc(x, y: i32) -> (proc(), i32) { return proc() {}, x + y }
        \\d :: proc(x, y: i32) -> (i32, Pair) { return x + y, {} }
        \\e :: proc(x: i32) -> Pair { return {x * 2, 1} }
        \\f :: proc(x, y: i32) -> (#sparse [Kind]i32, i32) { return #sparse [Kind]i32{}, x + y }
        \\g :: proc(x, y: i32) -> (#sparse [Kind]Pair, i32) {
        \\    return #sparse [Kind]Pair{.One = {x + y, 1}, .Two = {}}, x
        \\}
        \\h :: proc() -> i32 { return #line }
        \\i :: proc(x, y: i32) -> (i32, i32) { return #line, x + y }
        \\
    ;

    try testing.expect_anchors(assert_return_value, .odin, source, &.{
        .{ 6, 39 },
        .{ 8, 41 },
        .{ 9, 39 },
        .{ 11, 52 },
        .{ 16, 38 },
    });
}

test "TIGER-1898 an odin return of many names takes time in proportion to them" {
    try testing.expect_linear(&.{
        .code = "TS026",
        .count = 100,
        .language = .odin,
        .path = "returned.odin",
        .source_of = returned_odin,
    });
}
