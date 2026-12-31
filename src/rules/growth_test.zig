const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const Language = scylla.Language;

const Shape = struct {
    copy: []const u8,
    count: u32 = 200,
    filler: []const u8 = "",
    filler_count: u32 = 0,
    head: []const u8 = "",
    language: Language,
    lead: []const u8 = "",
    middle: []const u8 = "",
    tail: []const u8 = "",
};

const branch_zig = "    if (first > #) try held(first) else try held(first);\n";
const branched_zig = branch_zig ++ branch_zig ++ branch_zig ++ branch_zig;
const call_python = "    held(first)\n    held(first)\n    held(first)\n    held(first)\n";
const call_script = "    held(first);\n    held(first);\n    held(first);\n    held(first);\n";
const copy_mark = "#";
const discarded_python = call_python ++ call_python;
const discarded_script = call_script ++ call_script;
const django_head = "from django.db import models\n\n\n";
const django_model = "class Held(models.Model):\n    size = models.IntegerField()\n\n\n";
const loop_zig = "    while (first < #) try held(first);\n";
const looped_zig = loop_zig ++ loop_zig ++ loop_zig ++ loop_zig ++ loop_zig ++ loop_zig;

const python_functions: Shape = .{
    .copy = "def run_#(first: int, items: list[int], held: dict, name: str) -> int:\n" ++
        "    return first\n\n\n",
    .count = 400,
    .language = .python,
};

fn SourceType(comptime shape: Shape) type {
    comptime assert(shape.copy.len > 0);
    comptime assert(shape.count > 0);

    return struct {
        fn of(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
            assert(count >= shape.count);

            var source: std.ArrayList(u8) = .empty;
            errdefer source.deinit(gpa);

            try source.appendSlice(gpa, shape.head);

            for (0..count) |index| {
                try append_copy(gpa, &source, shape.lead, @intCast(index));
            }

            try source.appendSlice(gpa, shape.middle);

            for (0..count) |index| {
                try append_copy(gpa, &source, shape.copy, @intCast(index));

                for (0..shape.filler_count) |_| try source.appendSlice(gpa, shape.filler);
            }

            try source.appendSlice(gpa, shape.tail);

            return source.toOwnedSlice(gpa);
        }
    };
}

fn append_copy(
    gpa: std.mem.Allocator,
    source: *std.ArrayList(u8),
    copy: []const u8,
    index: u32,
) !void {
    assert(copy.len <= std.math.maxInt(u32));
    assert(index < std.math.maxInt(u32));

    var parts = std.mem.splitSequence(u8, copy, copy_mark);

    try source.appendSlice(gpa, parts.first());

    for (0..copy.len) |_| {
        const part = parts.next() orelse break;

        try source.print(gpa, "{d}{s}", .{ index, part });
    }
}

fn expect_linear(comptime shape: Shape, codes: []const []const u8) !void {
    comptime assert(shape.copy.len > 0);
    assert(codes.len > 0);

    const path = switch (shape.language) {
        .go => "held.go",
        .javascript => "held.js",
        .odin => "held.odin",
        .python => "held.py",
        .rust => "held.rs",
        .typescript => "held.ts",
        .zig => "held.zig",
        .css, .markup => comptime unreachable,
    };

    for (codes) |code| {
        try testing.expect_linear(&.{
            .code = code,
            .count = shape.count,
            .language = shape.language,
            .path = path,
            .source_of = SourceType(shape).of,
        });
    }
}

test "TIGER-1864 python functions take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first: int, second: int) -> int:\n    return first\n\n\n",
            .filler = "pass\n",
            .filler_count = 20,
            .language = .python,
        },
        &.{"TS003"},
    );

    try expect_linear(
        .{
            .copy = "def main(first: int) -> int:\n    return first\n\n\n",
            .filler = "pass\n",
            .filler_count = 20,
            .language = .python,
        },
        &.{"TS048"},
    );
}

test "TIGER-1865 typed parameters of typescript and rust take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "function run#(first: number, second: number): number {\n" ++
                "    return first + second;\n}\n\n",
            .count = 100,
            .filler = ";\n",
            .filler_count = 60,
            .language = .typescript,
        },
        &.{"TS033"},
    );

    try expect_linear(
        .{
            .copy = "fn run_#(a: A1, b: B1, c: C1, d: D1, e: E1, f: F1) {}\n",
            .count = 100,
            .filler = "1;\n",
            .filler_count = 60,
            .head = "fn outer() {\n",
            .language = .rust,
            .tail = "}\n",
        },
        &.{"TS033"},
    );
}

test "TIGER-1866 annotated python parameters take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "from held import Kept#\n\n\ndef read_#(held: Kept#) -> int:\n" ++
                "    return 1\n\n\n",
            .language = .python,
        },
        &.{"TS022"},
    );

    try expect_linear(
        .{
            .copy = "class Held#:\n    size: int\n\n\ndef read_#(held: Held#) -> int:\n" ++
                "    return held.size\n\n\n",
            .language = .python,
        },
        &.{"TS022"},
    );
}

test "TIGER-1867 typed zig parameters take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "fn made_#(comptime T: type, value: T) T {\n    return value;\n}\n\n",
            .language = .zig,
        },
        &.{"TS022"},
    );

    try expect_linear(
        .{
            .copy = "fn sum_#(first: u32, second: u32) u32 {\n    return first + second;\n}\n\n",
            .count = 400,
            .language = .zig,
        },
        &.{"TS022"},
    );
}

test "TIGER-1868 short names take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "class Held#(models.Model):\n    a = models.IntegerField(null=True)\n" ++
                "    b = models.TextField()\n\n\n",
            .head = django_head,
            .language = .python,
        },
        &.{"TS037"},
    );

    try expect_linear(
        .{
            .copy = "const Held# = union(enum) { a: u32, b: void };\n",
            .language = .zig,
        },
        &.{"TS037"},
    );

    try expect_linear(
        .{
            .copy = "{ let a, b, c, d, e, f, g, h; }\n",
            .count = 100,
            .language = .typescript,
        },
        &.{"TS037"},
    );
}

test "TIGER-1869 declarations of one block take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    const made# = items.map((item) => item + #);\n",
            .head = "function run(items: number[]): void {\n",
            .language = .typescript,
            .tail = "}\n",
        },
        &.{"TS043"},
    );

    try expect_linear(
        .{
            .copy = "let value# = #;\n",
            .language = .typescript,
        },
        &.{"TS043"},
    );
}

test "TIGER-1870 zig allocations of one function take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    const held# = try gpa.alloc(u8, #);\n    defer gpa.free(held#);\n\n",
            .head = "const std = @import(\"std\");\n\nfn run(gpa: std.mem.Allocator) !void {\n",
            .language = .zig,
            .tail = "}\n",
        },
        &.{"TS046"},
    );
}

test "TIGER-1871 returned values of one file take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "const made# = (value: number) => value + #;\n",
            .language = .typescript,
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = "function made#(value = #) {\n    return value;\n}\n\n",
            .language = .javascript,
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = "    made_# = lambda value: value + #\n",
            .count = 400,
            .head = "def run() -> None:\n",
            .language = .python,
        },
        &.{"TS026"},
    );
}

test "TIGER-1872 typed returns of one file take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "const Held# = struct {\n    size: u32,\n};\n\nfn made_#() Held# {\n" ++
                "    return .{ .size = # };\n}\n\n",
            .language = .zig,
        },
        &.{"TS026"},
    );

    try expect_linear(python_functions, &.{"TS026"});
}

test "TIGER-1874 members of one zig container take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    kind#,\n",
            .count = 1000,
            .head = "const Held = enum {\n",
            .language = .zig,
            .tail = "};\n",
        },
        &.{ "TS025", "TS032" },
    );

    try expect_linear(
        .{
            .copy = "    size#: u32,\n",
            .count = 1000,
            .head = "const Held = struct {\n",
            .language = .zig,
            .tail = "};\n",
        },
        &.{ "TS025", "TS032", "TS042" },
    );

    try expect_linear(
        .{
            .copy = "    pub const Held# = enum { first, last };\n" ++
                "    fn run_#(text: []const u8) ?kinds.Held# {\n" ++
                "        return std.meta.stringToEnum(kinds.Held#, text);\n    }\n",
            .count = 50,
            .head = "const kinds = struct {\n",
            .language = .zig,
            .tail = "};\n",
        },
        &.{ "TS025", "TS032", "TS042" },
    );
}

test "TIGER-1875 discarded python calls take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first: int) -> None:\n" ++ discarded_python,
            .filler = "    held\n",
            .filler_count = 8,
            .head = "def held(first: int) -> int:\n    return first\n\n\n",
            .language = .python,
        },
        &.{"TS017"},
    );
}

test "TIGER-1876 discarded script calls take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "function run#(first: number): void {\n" ++ discarded_script ++ "}\n\n",
            .count = 100,
            .filler = ";\n",
            .filler_count = 16,
            .head = "function held(first: number): number {\n    return first;\n}\n\n",
            .language = .typescript,
        },
        &.{"TS017"},
    );

    try expect_linear(
        .{
            .copy = "const Held# = class {\n    size(): number {\n        return 1;\n    }\n" ++
                "};\n\n" ++
                "function run#(): void {\n    const held = new Held#();\n    held.size();\n}\n\n",
            .language = .typescript,
        },
        &.{"TS017"},
    );
}

test "TIGER-1877 nested functions take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    def nested_#(value: int) -> int:\n        return value + first\n\n",
            .head = "def run(first: int) -> int:\n",
            .language = .python,
            .tail = "    return first\n",
        },
        &.{"TS014"},
    );

    try expect_linear(
        .{
            .copy = "    function nested#(value) {\n        return value + first;\n    }\n",
            .head = "function run(first) {\n",
            .language = .javascript,
            .tail = "    return first;\n}\n",
        },
        &.{"TS014"},
    );

    try expect_linear(
        .{
            .copy = "    function nested#(value) {\n        return value + first;\n    }\n" ++
                "    if (first === #) return nested#;\n",
            .head = "function run(first) {\n",
            .language = .javascript,
            .tail = "    return first;\n}\n",
        },
        &.{"TS014"},
    );
}

test "TIGER-1877 the returns of one function take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    if first == #:\n        return first\n\n",
            .head = "def run(first: int) -> object:\n    def nested(value: int) -> int:\n" ++
                "        return value + first\n\n",
            .language = .python,
            .tail = "    return nested\n",
        },
        &.{"TS014"},
    );

    try expect_linear(
        .{
            .copy = "    if (first === #) return first;\n",
            .head = "function run(first) {\n    function nested(value) {\n" ++
                "        return value + first;\n    }\n",
            .language = .javascript,
            .tail = "    return nested;\n}\n",
        },
        &.{"TS014"},
    );

    try expect_linear(
        .{
            .copy = "    if (first == #) return first;\n",
            .head = "fn run(first: u32) u32 {\n    const nested = struct {\n" ++
                "        fn of(value: u32) u32 {\n            return value + 1;\n" ++
                "        }\n    }.of;\n\n",
            .language = .zig,
            .tail = "    return nested(first);\n}\n",
        },
        &.{"TS014"},
    );
}

test "TIGER-1878 parameters take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first: int) -> int:\n    made = lambda value: value + first\n" ++
                "    return made(#)\n\n\n",
            .count = 400,
            .language = .python,
        },
        &.{"TS034"},
    );
}

test "TIGER-1879 functions beside django models take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first: int) -> None:\n    second = first + #\n",
            .filler = "    held()\n",
            .filler_count = 8,
            .head = django_head,
            .language = .python,
        },
        &.{"TS061"},
    );
}

test "TIGER-1880 attribute writes of a django view take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    held_# = Held.objects.get(pk=#)\n    held_#.size = 1\n    held_#.save()\n",
            .count = 100,
            .head = django_head ++ django_model ++ "def run() -> None:\n",
            .language = .python,
        },
        &.{"TS061"},
    );
}

test "TIGER-1881 django views and classes take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def view_#(request):\n    return Held.objects.filter(size=#)[:10]\n\n\n",
            .count = 400,
            .head = django_head ++ django_model,
            .language = .python,
        },
        &.{"TS062"},
    );

    try expect_linear(
        .{
            .copy = "class Kind#(Enum):\n    FIRST = 1\n    LAST = 2\n\n\n",
            .head = "from enum import Enum\n\n" ++ django_head ++ django_model,
            .language = .python,
        },
        &.{"TS062"},
    );
}

test "TIGER-1882 subscripts of a django function take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    held[#] = first\n",
            .count = 100,
            .head = django_head ++ "def run(first: int, held: dict) -> None:\n",
            .language = .python,
        },
        &.{"TS062"},
    );
}

test "TIGER-1883 python functions beside each other take time in proportion to their number" {
    try expect_linear(python_functions, &.{"TS033"});
}

test "TIGER-1884 statements of one zig function take time in proportion to their number" {
    const head = "fn held(size: u32) !void {\n    if (size == 0) return error.Empty;\n}\n\n" ++
        "fn run(first: u32) !void {\n";

    try expect_linear(
        .{ .copy = branched_zig, .count = 100, .head = head, .language = .zig, .tail = "}\n" },
        &.{"TS022"},
    );

    try expect_linear(
        .{ .copy = looped_zig, .count = 100, .head = head, .language = .zig, .tail = "}\n" },
        &.{"TS022"},
    );
}

test "TIGER-1886 named callback types take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "Handler# = Callable[[int], None]\n\n\n" ++
                "def run_#(handler: Handler#, first: int) -> None:\n    handler(first)\n\n\n",
            .count = 150,
            .head = "from typing import Callable\n\n",
            .language = .python,
        },
        &.{ "TS022", "TS034" },
    );

    try expect_linear(
        .{
            .copy = "type Handler# = fn(u32);\n\n" ++
                "fn run_#(handler: Handler#, first: u32) {\n    handler(first);\n}\n\n",
            .count = 150,
            .language = .rust,
        },
        &.{"TS034"},
    );

    try expect_linear(
        .{
            .copy = "const Handler# = *const fn (u32) void;\n\n" ++
                "fn run_#(handler: Handler#, first: u32) void {\n    handler(first);\n}\n\n",
            .count = 150,
            .language = .zig,
        },
        &.{ "TS022", "TS034" },
    );

    try expect_linear(
        .{
            .copy = "const Held# = struct {\n    const Handler = *const fn (u32) void;\n\n" ++
                "    fn run(handler: Handler, first: u32) void {\n        handler(first);\n" ++
                "    }\n};\n\n",
            .count = 150,
            .language = .zig,
        },
        &.{ "TS022", "TS034" },
    );
}

test "TIGER-1888 rust functions with integer types take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "use held::first_#;\npub fn run_#(first: c_int, second: c_int) {}\n",
            .language = .rust,
        },
        &.{"TS027"},
    );

    try expect_linear(
        .{
            .copy = "fn run_#(items: &[u32], first: usize) -> usize {\n" ++
                "    held(&items, first);\n" ++
                "    return first + #;\n}\n",
            .language = .rust,
        },
        &.{"TS027"},
    );
}

test "TIGER-1887 the methods of one python class take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    def run_#(self, first: int) -> None:\n        self.run_#(None)\n\n",
            .filler = "    pass\n",
            .filler_count = 20,
            .head = "class Held:\n",
            .language = .python,
        },
        &.{"TS063"},
    );
}

test "TIGER-1892 calls of a foreign method take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "const Held# = struct {\n    fn size(held: *const Held#) u32 {\n" ++
                "        return held.kept;\n    }\n};\n\n" ++
                "fn run_#(first: *const Other) void {\n    _ = first.size();\n}\n\n",
            .language = .zig,
        },
        &.{ "TS016", "TS028" },
    );

    try expect_linear(
        .{
            .copy = "class Held# {\n    size() {}\n}\n\nfunction run#(first: Other) {\n" ++
                "    first.size();\n}\n\n",
            .count = 300,
            .language = .typescript,
        },
        &.{"TS016"},
    );

    try expect_linear(
        .{
            .copy = "struct Held#;\n\nimpl Held# {\n    fn size(&self) {}\n}\n\n" ++
                "fn run_#(first: &Other) {\n    first.size();\n}\n\n",
            .count = 300,
            .language = .rust,
        },
        &.{"TS016"},
    );

    try expect_linear(
        .{
            .copy = "class Held#:\n    def size(self) -> int:\n        return #\n\n\n" ++
                "def run_#(first: Other):\n    first.size()\n\n\n",
            .count = 300,
            .language = .python,
        },
        &.{ "TS016", "TS063" },
    );
}

test "TIGER-1892 the members of one class take time in proportion to their number" {
    const codes = &.{ "TS025", "TS032", "TS037", "TS042" };

    try expect_linear(
        .{
            .copy = "    run#(): number {\n        return #;\n    }\n",
            .head = "class Held {\n",
            .language = .typescript,
            .tail = "}\n",
        },
        codes,
    );

    try expect_linear(
        .{
            .copy = "    run#() {\n        return #;\n    }\n",
            .head = "class Held {\n",
            .language = .javascript,
            .tail = "}\n",
        },
        codes,
    );

    try expect_linear(
        .{
            .copy = "    run#(first) {\n        held.run#(first);\n    },\n",
            .count = 300,
            .head = "const held = {\n",
            .language = .javascript,
            .tail = "};\n",
        },
        &.{"TS028"},
    );
}

test "TIGER-1892 the fields of many classes take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "const Held# = struct {\n    gpa: std.mem.Allocator,\n" ++
                "    fixed: std.heap.FixedBufferAllocator,\n\n" ++
                "    fn run(held: *Held#) !void {\n        _ = try held.gpa.alloc(u8, #);\n" ++
                "        _ = try held.fixed.allocator().alloc(u8, #);\n    }\n};\n\n",
            .count = 100,
            .language = .zig,
        },
        &.{"TS016"},
    );

    try expect_linear(
        .{
            .copy = "class Held#:\n    def __init__(self):\n" ++
                "        self.kept: Held0 = Held0()\n\n" ++
                "    def size(self):\n        return self.kept.size()\n\n\n",
            .count = 350,
            .language = .python,
        },
        &.{"TS063"},
    );

    try expect_linear(
        .{
            .copy = "class Held#(forms.ModelForm):\n    class Meta:\n        model = Held\n" ++
                "        exclude = []\n        fields = []\n        labels = {}\n" ++
                "        widgets = {}\n\n\n",
            .head = django_head ++ "from django import forms\n\n\n" ++ django_model,
            .language = .python,
        },
        &.{"TS005"},
    );

    try expect_linear(
        .{
            .copy = "class Held#(models.Model):\n" ++
                "    kept = models.ManyToManyField(Kept, related_name=\"held_#\")\n\n\n" ++
                "def run_#(first):\n    first.held_#.update(size=#)\n\n\n",
            .count = 400,
            .head = django_head,
            .language = .python,
        },
        &.{"TS016"},
    );
}

test "TIGER-1892 python raises and imports take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first: list[int]) -> list[int]:\n    if first == #:\n" ++
                "        raise ValueError(f\"held {first}\")\n\n    return [first]\n\n\n",
            .count = 300,
            .language = .python,
        },
        &.{"TS016"},
    );

    try expect_linear(
        .{
            .copy = "import held_#.kept\n\n\ndef run_#(first: str) -> str:\n" ++
                "    return held_#.kept.copy(first)\n\n\n",
            .count = 300,
            .language = .python,
        },
        &.{"TS016"},
    );

    try expect_linear(
        .{
            .copy = "from held_# import held\n",
            .count = 1000,
            .language = .python,
            .tail = "\n\ndef run(first: held) -> int:\n    return keep(first)\n",
        },
        &.{"TS022"},
    );

    try expect_linear(
        .{
            .copy = "held_# = #\n\n\ndef run_#():\n    global held_#\n\n\n",
            .count = 1200,
            .language = .python,
        },
        &.{"TS013"},
    );
}

test "TIGER-1892 reported names take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "const heldSize# = #;\n",
            .count = 300,
            .language = .zig,
        },
        &.{"TS032"},
    );

    try expect_linear(
        .{ .copy = "fn runHeld#() {}\n", .count = 400, .language = .rust },
        &.{"TS032"},
    );
}

test "TIGER-1892 callbacks and closures take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def held_#_callback(first: int) -> int:\n    return first\n\n\n" ++
                "def run_#(first: int) -> int:\n    return keep(first)\n\n\n",
            .count = 100,
            .language = .python,
        },
        &.{"TS057"},
    );

    try expect_linear(
        .{
            .copy = "function held#Callback(first) {\n    return first;\n}\n\n" ++
                "function run#(first) {\n    return keep(first);\n}\n\n",
            .count = 100,
            .language = .javascript,
        },
        &.{"TS057"},
    );

    try expect_linear(
        .{
            .copy = "function run#(first) {\n    const keep# = () => {\n        first -= 1;\n" ++
                "    };\n    while (first > 0) {\n        keep#();\n    }\n}\n\n",
            .count = 100,
            .language = .javascript,
        },
        &.{"TS006"},
    );

    try expect_linear(
        .{
            .copy = "let run# = (first, second) => first;\nrun# = (first, second) => second;\n" ++
                "run#(null, #);\n",
            .language = .javascript,
        },
        &.{"TS063"},
    );
}

test "TIGER-1892 the statements of one function take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    await held(first);\n",
            .count = 400,
            .head = "async function run(first) {\n",
            .language = .javascript,
            .tail = "}\n",
        },
        &.{"TS054"},
    );

    try expect_linear(
        .{
            .copy = "    items.map((size) => size + #);\n",
            .count = 700,
            .head = "async function run(items: number[]) {\n",
            .language = .typescript,
            .tail = "}\n",
        },
        &.{"TS052"},
    );

    try expect_linear(
        .{
            .copy = "    const held_# = first / 3;\n",
            .count = 250,
            .head = "fn run(first: u32) void {\n",
            .language = .zig,
            .tail = "}\n",
        },
        &.{"TS040"},
    );

    try expect_linear(
        .{
            .copy = "    if (first != #) keep(first) else held(first);\n",
            .count = 600,
            .head = "fn run(first: u32) void {\n",
            .language = .zig,
            .tail = "}\n",
        },
        &.{"TS038"},
    );
}

test "TIGER-1892 python loops take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first, items, held, name):\n" ++
                "    while first < #:\n        first += 1\n\n\n",
            .count = 500,
            .language = .python,
        },
        &.{"TS006"},
    );
}

test "TIGER-1892 the arguments of rust macros take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "fn run_#(a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) {\n" ++
                "    println!(\"{}\", a + b + c + d + e + f);\n}\n\n",
            .count = 100,
            .language = .rust,
        },
        &.{ "TS027", "TS033" },
    );
}

const guarded_head = "const Held = struct { count: u32, size: u32 };\n" ++
    "fn run(held: *Held, items: []const u32, index: u32, maybe: ?u32, other: bool) void {\n";

test "TIGER-1892 the guards of one zig function take time in proportion to their number" {
    const copies = [_][]const u8{
        "    if (other) return;\n    if (maybe != null) held.size = maybe.?;\n",
        "    held.size = if (maybe != null and maybe.? > #) 1 else 0;\n",
        "    if (index >= items.len) return;\n    held.size = items[index];\n",
        "    if (other) return;\n    if (index < items.len) held.size = items[index];\n",
        "    if (index >= items.len) {\n        held.count = #;\n        return;\n    }\n" ++
            "    held.size = items[index];\n",
        "    const at_# = index;\n    if (at_# >= items.len) return;\n" ++
            "    held.size = items[at_#];\n",
        "    {\n        if (index >= items.len) return;\n" ++
            "        held.size = items[index];\n    }\n",
        "    if (items.len > 0) held.size = items[0];\n",
        "    if (index > 1#) return;\n    held.size = index + 1;\n",
        "    if (index < 1#) held.size = index + 1;\n",
        "    if (index > 1#) return;\n    held.size = @intCast(index);\n",
        "    assert(held.size < 100);\n    held.size = @intCast(index);\n",
    };

    inline for (copies) |copy| {
        try expect_linear(
            .{
                .copy = copy,
                .head = guarded_head,
                .language = .zig,
                .tail = "}\n",
            },
            &.{"TS022"},
        );
    }

    try expect_linear(
        .{
            .copy = "    held.size = @intCast(index);\n",
            .count = 500,
            .head = guarded_head,
            .language = .zig,
            .tail = "}\n",
        },
        &.{"TS022"},
    );
}

test "TIGER-1892 zig statements after many guards take time in proportion to their number" {
    const copies = [_][]const u8{
        "    for (0..index) |at| held.size = at;\n",
        "    const at_# = index;\n    assert(at_# < 10);\n    held.size = items[at_#];\n",
    };

    inline for (copies) |copy| {
        try expect_linear(
            .{
                .copy = copy,
                .head = guarded_head,
                .language = .zig,
                .lead = "    if (held.count == 1#) return;\n",
                .middle = "    if (index > 10) return;\n",
                .tail = "}\n",
            },
            &.{"TS022"},
        );
    }
}

test "TIGER-1892 the callers of one large zig function take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "fn run_#(items: []const u32, index: u32, maybe: ?u32) u32 {\n" ++
                "    return held(items, index, maybe);\n}\n",
            .count = 100,
            .head = "fn held(items: []const u32, index: u32, maybe: ?u32) u32 {\n",
            .language = .zig,
            .lead = "    if (index > 1#) return 1;\n",
            .middle = "    if (maybe == null) return 0;\n    if (index >= items.len) return 0;\n" ++
                "    return items[index] + maybe.?;\n}\n",
        },
        &.{"TS022"},
    );
}

test "TIGER-1892 the stored fields of many zig containers take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "const Held# = struct {\n    size: u32,\n" ++
                "    fn read(held: *const Held#, items: []const u32) u32 {\n" ++
                "        return items[held.size];\n    }\n" ++
                "    fn keep(held: *Held#, size: u32) void {\n" ++
                "        held.size = size;\n    }\n};\n",
            .count = 100,
            .language = .zig,
        },
        &.{"TS022"},
    );
}

test "TIGER-1892 the types of python parameters take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "def run_#(first: Held):\n    from held.kind_# import Held\n" ++
                "    return Held(first)\n\n\n",
            .count = 500,
            .language = .python,
        },
        &.{"TS022"},
    );

    try expect_linear(
        .{
            .copy = "def run_#(first: \"Held#\"):\n    pass\n\n\n",
            .count = 1000,
            .language = .python,
        },
        &.{"TS019"},
    );

    try expect_linear(
        .{
            .copy = "def run_#(first: \"Held\"):\n    from held.kind_# import Held\n\n\n",
            .count = 300,
            .language = .python,
        },
        &.{"TS019"},
    );

    try expect_linear(
        .{
            .copy = "size_# = held.size_#\nsize_#.count = #\nsize_#.first = #\n" ++
                "size_#.kept = #\nsize_#.name = #\n",
            .count = 800,
            .filler = "size = 1\n",
            .filler_count = 8,
            .head = "import held\n",
            .language = .python,
        },
        &.{"TS013"},
    );
}

test "TIGER-1892 the calls of a zig method take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "fn run_#(held: *Held, index: u32) void {\n" ++
                "    held.size = held.read(index);\n}\n",
            .count = 300,
            .head = "const Held = struct {\n    items: []const u32,\n    size: u32,\n" ++
                "    fn read(held: *const Held, index: u32) u32 {\n" ++
                "        return held.items[index];\n    }\n};\n",
            .language = .zig,
        },
        &.{"TS022"},
    );
}

test "TIGER-1894 the branches of one chain take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    elif first == #:\n        return #\n",
            .count = 500,
            .head = "def run(first: int) -> int:\n    if first < 0:\n        return 0\n",
            .language = .python,
        },
        &.{ "TS004", "TS026", "TS043" },
    );

    inline for (.{ .javascript, .typescript }) |language| {
        try expect_linear(
            .{
                .copy = " else if (first === #) {\n        return #;\n    }",
                .count = 500,
                .head = "function run(first) {\n    if (first < 0) {\n        return 0;\n    }",
                .language = language,
                .tail = "\n}\n",
            },
            &.{"TS026"},
        );
    }

    try expect_linear(
        .{
            .copy = " else if (first == #) {\n        return #;\n    }",
            .count = 500,
            .head = "fn run(first: u32) u32 {\n    if (first > 9000) {\n        return 0;\n    }",
            .language = .zig,
            .tail = "\n\n    return first;\n}\n",
        },
        &.{ "TS026", "TS030" },
    );

    try expect_linear(
        .{
            .copy = " else if first == # {\n        return #\n    }",
            .count = 500,
            .head = "package run\n\nfunc run(first int) int {\n    if first < 0 {\n" ++
                "        return 0\n    }",
            .language = .go,
            .tail = "\n\n    return first\n}\n",
        },
        &.{"TS026"},
    );
}

test "TIGER-1894 the terms of one returned sum take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "\n        + size_#",
            .count = 500,
            .head = "def run(first: int) -> int:\n    return (first",
            .language = .python,
            .tail = ")\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = "\n        + (first + size_#)",
            .count = 300,
            .head = "def run(first: int) -> int:\n    return (1",
            .language = .python,
            .tail = ")\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = "\n        + size_#",
            .count = 500,
            .head = "fn run(first: u32) u32 {\n    return first",
            .language = .zig,
            .tail = ";\n}\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = "\n        + size_#",
            .count = 500,
            .head = "fn run(first: u32) -> u32 {\n    return first",
            .language = .rust,
            .tail = ";\n}\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = " +\n        size_#",
            .count = 500,
            .head = "package run\n\nfunc run(first int) int {\n    return first",
            .language = .go,
            .tail = "\n}\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = " +\n        size_#",
            .count = 500,
            .head = "package run\n\nrun :: proc(first: int) -> int {\n    return first",
            .language = .odin,
            .tail = "\n}\n",
        },
        &.{"TS026"},
    );
}

test "TIGER-1894 a call in each branch takes time in proportion to their number" {
    try expect_linear(
        .{
            .copy = " else if (first == #) {\n        _ = held(#);\n    }",
            .count = 400,
            .head = "fn held(first: u32) u32 {\n    return first;\n}\n\n" ++
                "fn run(first: u32) u32 {\n    if (first > 9000) {\n        _ = held(1);\n    }",
            .language = .zig,
            .tail = "\n\n    return first;\n}\n",
        },
        &.{ "TS001", "TS016" },
    );

    try expect_linear(
        .{
            .copy = " catch\n        held(#)",
            .count = 400,
            .head = "fn held(first: u32) !u32 {\n    return first;\n}\n\n" ++
                "fn run(first: u32) !u32 {\n    return held(first)",
            .language = .zig,
            .tail = ";\n}\n",
        },
        &.{ "TS001", "TS016" },
    );

    try expect_linear(
        .{
            .copy = " else if first == # {\n        held(#)\n    }",
            .count = 400,
            .head = "package run\n\nfunc held(first int) int {\n    return first\n}\n\n" ++
                "func run(first int) int {\n    if first < 0 {\n        held(1)\n    }",
            .language = .go,
            .tail = "\n\n    return first\n}\n",
        },
        &.{ "TS001", "TS016" },
    );

    try expect_linear(
        .{
            .copy = "    elif first == #:\n        held(#)\n",
            .count = 400,
            .head = "def held(first: int) -> int:\n    return first\n\n\n" ++
                "def run(first: int) -> int:\n    if first < 0:\n        held(1)\n",
            .language = .python,
            .tail = "    return first\n",
        },
        &.{ "TS001", "TS017" },
    );

    inline for (.{ .javascript, .typescript }) |language| {
        try expect_linear(
            .{
                .copy = " else if (first === #) {\n        held(#);\n    }",
                .count = 400,
                .head = "function held(first) {\n    return first;\n}\n\n" ++
                    "function run(first) {\n    if (first < 0) {\n        held(1);\n    }",
                .language = language,
                .tail = "\n}\n",
            },
            &.{ "TS001", "TS005", "TS013" },
        );
    }
}

test "TIGER-1894 a write in each branch takes time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    elif first == #:\n        size = #\n",
            .count = 400,
            .head = "def run(first: int) -> int:\n    size = 0\n\n" ++
                "    if first < 0:\n        size = 1\n",
            .language = .python,
            .tail = "\n    return size\n",
        },
        &.{"TS026"},
    );
}

test "TIGER-1894 the links of one expression take time in proportion to their number" {
    inline for (.{ .javascript, .typescript }) |language| {
        try expect_linear(
            .{
                .copy = "first === # ? held(#) :\n        ",
                .count = 400,
                .head = "function held(first) {\n    return first;\n}\n\n" ++
                    "function run(first) {\n    return ",
                .language = language,
                .tail = "first;\n}\n",
            },
            &.{ "TS001", "TS005", "TS013", "TS039", "TS047" },
        );

        try expect_linear(
            .{
                .copy = "\n        .held(#)",
                .count = 400,
                .head = "function run(first) {\n    return first",
                .language = language,
                .tail = ";\n}\n",
            },
            &.{ "TS001", "TS005", "TS013" },
        );
    }

    try expect_linear(
        .{
            .copy = "held(#) if first == # else\n        ",
            .count = 500,
            .head = "def held(first: int) -> int:\n    return first\n\n\n" ++
                "def run(first: int) -> int:\n    return (",
            .language = .python,
            .tail = "first)\n",
        },
        &.{ "TS001", "TS039" },
    );

    try expect_linear(
        .{
            .copy = "\n        .held(#)",
            .count = 400,
            .head = "def run(first: Held) -> Held:\n    return (first",
            .language = .python,
            .tail = ")\n",
        },
        &.{ "TS001", "TS020" },
    );

    try expect_linear(
        .{
            .copy = "if (first == #) held(#) else\n        ",
            .count = 400,
            .head = "fn held(first: u32) u32 {\n    return first;\n}\n\n" ++
                "fn run(first: u32) u32 {\n    return ",
            .language = .zig,
            .tail = "first;\n}\n",
        },
        &.{ "TS001", "TS016", "TS047" },
    );

    try expect_linear(
        .{
            .copy = "\n        .held(#)",
            .count = 400,
            .head = "fn run(first: Held) Held {\n    return first",
            .language = .zig,
            .tail = ";\n}\n",
        },
        &.{ "TS001", "TS016", "TS063" },
    );

    try expect_linear(
        .{
            .copy = "\n        .held(#)",
            .count = 400,
            .head = "fn run(first: Held) -> Held {\n    first",
            .language = .rust,
            .tail = "\n}\n",
        },
        &.{ "TS001", "TS016" },
    );
}

test "TIGER-1895 branches on one line take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "if first > # { held() } else { kept() } ",
            .count = 400,
            .head = "fn run(first: u32) { ",
            .language = .rust,
            .tail = "}\n",
        },
        &.{ "TS016", "TS030", "TS038" },
    );

    try expect_linear(
        .{
            .copy = "if (!first) held() else kept(); ",
            .count = 400,
            .head = "fn run(first: bool) void { ",
            .language = .zig,
            .tail = "}\n",
        },
        &.{ "TS016", "TS030", "TS038" },
    );
}

test "TIGER-1896 the branches of a zig chain take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = " else if (first == #) {\n        return #;\n    }",
            .count = 400,
            .head = "fn run(first: u32) u32 {\n    if (first > 9) {\n        return 0;\n    }",
            .language = .zig,
            .tail = "\n\n    return 7;\n}\n",
        },
        &.{"TS022"},
    );

    try expect_linear(
        .{
            .copy = "\n    else if (first == #)\n        #",
            .count = 100,
            .head = "fn run(first: u32) u32 {\n    const size: u32 = if (first > 9)\n        0",
            .language = .zig,
            .tail = "\n    else\n        7;\n\n    return size;\n}\n",
        },
        &.{"TS030"},
    );
}

test "TIGER-1896 a plain write in each branch takes time in proportion to their number" {
    try expect_linear(
        .{
            .copy = " else if first == # {\n\t\tsize = #\n\t}",
            .count = 400,
            .head = "package p\n\nfunc run(first int) int {\n\tsize := 0\n\n" ++
                "\tif first > 9 {\n\t\tsize = 1\n\t}",
            .language = .go,
            .tail = "\n\n\treturn size\n}\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = " else if first == # {\n\t\tsize = #\n\t}",
            .count = 400,
            .head = "package p\n\nrun :: proc(first: int) -> int {\n\tsize := 0\n\n" ++
                "\tif first > 9 {\n\t\tsize = 1\n\t}",
            .language = .odin,
            .tail = "\n\n\treturn size\n}\n",
        },
        &.{"TS026"},
    );

    try expect_linear(
        .{
            .copy = " else if (first == #) {\n        size = #;\n    }",
            .count = 400,
            .head = "fn run(first: u32) u32 {\n    var size: u32 = 0;\n\n" ++
                "    if (first > 9) {\n        size = 1;\n    }",
            .language = .zig,
            .tail = "\n\n    return size;\n}\n",
        },
        &.{ "TS022", "TS026" },
    );

    inline for (.{ .javascript, .typescript }) |language| {
        try expect_linear(
            .{
                .copy = " else if (first === #) {\n        size = #;\n    }",
                .count = 800,
                .head = "function run(first) {\n    let size = 0;\n\n" ++
                    "    if (first > 9) {\n        size = 1;\n    }",
                .language = language,
                .tail = "\n\n    return size;\n}\n",
            },
            &.{"TS026"},
        );
    }

    try expect_linear(
        .{
            .copy = "    elif first == #:\n        size = #\n",
            .count = 800,
            .head = "def run(first: int) -> int:\n    size = 0\n\n" ++
                "    if first < 0:\n        size = 1\n",
            .language = .python,
            .tail = "\n    return size\n",
        },
        &.{ "TS022", "TS026", "TS045" },
    );
}

test "TIGER-1896 the names of one declaration take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "#, ",
            .count = 600,
            .head = "package p\n\n",
            .language = .odin,
            .lead = "size_#, ",
            .middle = "last :: ",
            .tail = "1\n",
        },
        &.{ "TS025", "TS032", "TS037", "TS042" },
    );

    try expect_linear(
        .{
            .copy = "#, ",
            .count = 600,
            .head = "package p\n\nconst ",
            .language = .go,
            .lead = "size_#, ",
            .middle = "last = ",
            .tail = "1\n",
        },
        &.{ "TS025", "TS032", "TS037", "TS042" },
    );

    try expect_linear(
        .{
            .copy = "#, ",
            .count = 1_200,
            .head = "package p\n\n",
            .language = .odin,
            .lead = "size_#, ",
            .middle = "last: int = ",
            .tail = "1\n",
        },
        &.{ "TS025", "TS042" },
    );
}

test "TIGER-1896 the functions of one statement take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "func() {}, ",
            .count = 500,
            .head = "package p\n\nfunc run() {\n\t",
            .language = .go,
            .lead = "size_#, ",
            .middle = "last := ",
            .tail = "func() {}\n}\n",
        },
        &.{ "TS002", "TS003", "TS015", "TS022", "TS026", "TS033", "TS034" },
    );

    try expect_linear(
        .{
            .copy = "proc() {}, ",
            .count = 500,
            .head = "package p\n\nrun :: proc() {\n\t",
            .language = .odin,
            .lead = "size_#, ",
            .middle = "last := ",
            .tail = "proc() {}\n}\n",
        },
        &.{ "TS002", "TS003", "TS014", "TS015", "TS022", "TS026", "TS033", "TS034" },
    );

    try expect_linear(
        .{
            .copy = "func() {}, ",
            .count = 500,
            .head = "package p\n\nvar ",
            .language = .go,
            .lead = "size_#, ",
            .middle = "last = ",
            .tail = "func() {}\n",
        },
        &.{ "TS004", "TS048" },
    );

    try expect_linear(
        .{
            .copy = "func() {}, ",
            .count = 1_000,
            .head = "package p\n\nvar rows = []func(){",
            .language = .go,
            .tail = "func() {}}\n",
        },
        &.{"TS015"},
    );
}

test "TIGER-1896 the closures of one line take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "|first: u32| first + 1, ",
            .count = 500,
            .head = "fn run() {\n    let rows = (",
            .language = .rust,
            .tail = "7);\n}\n",
        },
        &.{"TS015"},
    );
}

test "TIGER-1904 overriding methods take time in proportion to their number" {
    const codes = [_][]const u8{ "TS025", "TS032", "TS037", "TS042" };

    try expect_linear(
        .{
            .copy = "    @override\n    def run_#(self, first, second, *, third):\n" ++
                "        return first\n\n",
            .head = "from typing import override\n\n\nclass Held(Base):\n",
            .language = .python,
        },
        &codes,
    );

    try expect_linear(
        .{
            .copy = "    override run#(first: string): string {\n        return first;\n    }\n",
            .head = "class Held extends Base {\n",
            .language = .typescript,
            .tail = "}\n",
        },
        &codes,
    );
}

test "TIGER-1904 overloads of one override take time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "    @overload\n    def run(self, first: Held#, second: str, third: str):\n" ++
                "        pass\n\n",
            .head = "from typing import overload, override\n\n\nclass Held(Base):\n",
            .language = .python,
            .tail = "    @override\n    def run(self, first, second, third):\n" ++
                "        return first\n",
        },
        &.{ "TS032", "TS033", "TS037" },
    );

    try expect_linear(
        .{
            .copy = "    run(first: Held#, second: string, third: string): void;\n",
            .head = "class Held extends Base {\n",
            .language = .typescript,
            .tail = "    override run(first: any, second: string, third: string): void {}\n}\n",
        },
        &.{ "TS032", "TS037" },
    );

    try expect_linear(
        .{
            .copy = "    get run(): number {\n        return #;\n    }\n",
            .head = "class Held extends Base {\n",
            .language = .typescript,
            .tail = "    override set run(first: number) {}\n}\n",
        },
        &.{"TS032"},
    );
}

test "TIGER-1904 the overload signatures of one scope take time in proportion to their number" {
    const implementation = "    run(first: any, second: string, third: string): void {}\n";
    const nested = "        go(first: Held#, second: string, third: string): void;\n";
    const signature = "    run(first: Held#, second: string, third: string): void;\n";

    const shapes = [_]Shape{
        .{
            .copy = signature,
            .head = "class Held {\n",
            .language = .typescript,
            .tail = implementation ++ "}\n",
        },
        .{
            .copy = signature,
            .head = "interface Held {\n",
            .language = .typescript,
            .tail = "}\n",
        },
        .{
            .copy = "    run#(first: string, second: string): void;\n",
            .head = "interface Held {\n",
            .language = .typescript,
            .tail = "}\n",
        },
        .{
            .copy = nested,
            .head = "class Held {\n    run(first: {\n",
            .language = .typescript,
            .tail = "    }, second: string, third: string): void;\n" ++ implementation ++ "}\n",
        },
        .{
            .copy = "    run(first: {\n" ++ nested ++ nested ++
                "    }, second: string, third: string): void;\n",
            .head = "class Held {\n",
            .language = .typescript,
            .tail = implementation ++ "}\n",
        },
    };

    inline for (shapes) |shape| {
        try expect_linear(shape, &.{"TS033"});
    }
}

test "TIGER-1904 a call beside each overload signature takes time in proportion to their number" {
    try expect_linear(
        .{
            .copy = "run(#, \"a\", \"b\");\n",
            .language = .typescript,
            .lead = "function run(first: Held#, second: string, third: string): void;\n",
            .middle = "function run(first: any, second: string, third: string): void {}\n",
        },
        &.{"TS033"},
    );
}

test "TIGER-1904 python aliases read past a comprehension take time in proportion to their number" {
    const parameter = "lambda value: #, ";
    const parameters = parameter ++ parameter ++ parameter ++ parameter;

    const nested =
        \\
        \\
        \\def run(value):
        \\    held = value
        \\    def inner_0():
        \\        swept = [other for other in (5,)]
        \\        def inner_1():
        \\            swept = [other for other in (5,)]
        \\            def inner_2():
        \\                swept = [other for other in (5,)]
        \\                def inner_3():
        \\                    swept = [other for other in (5,)]
        \\                    def inner_4():
        \\                        swept = [other for other in (5,)]
        \\                        def inner_5():
        \\                            swept = [other for other in (5,)]
        \\
    ;

    try expect_linear(
        .{
            .copy = "                            keep(lambda: held)\n",
            .language = .python,
            .lead = "keep(" ++ parameters ++ parameters ++ parameters ++ parameters ++ ")\n",
            .middle = nested,
            .tail = "\n    return inner_0\n",
        },
        &.{"TS045"},
    );
}
