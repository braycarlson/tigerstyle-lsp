const std = @import("std");
const assert = std.debug.assert;
const testing = @import("../testing.zig");

test "SCYLLA-1948 javascript calls through one object take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .javascript,
        .path = "members.js",
        .source_of = javascript_members,
    });
}

test "SCYLLA-1948 python calls in one function take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .python,
        .path = "calls.py",
        .source_of = python_calls,
    });
}

test "SCYLLA-1948 typescript calls on one variable take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .typescript,
        .path = "local.ts",
        .source_of = typescript_local,
    });
}

test "SCYLLA-1948 zig calls on one variable take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .zig,
        .path = "local.zig",
        .source_of = zig_local,
    });
}

test "SCYLLA-1948 zig calls between methods of one struct take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .zig,
        .path = "methods.zig",
        .source_of = zig_methods,
    });
}

test "TIGER-1483 the alias calls of one go function take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .go,
        .path = "aliases.go",
        .source_of = go_aliases,
    });
}

test "TIGER-1483 the calls of an odin group take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .odin,
        .path = "groups.odin",
        .source_of = odin_groups,
    });
}

test "TIGER-1483 the calls of a rust trait impl take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .rust,
        .path = "conversions.rs",
        .source_of = rust_conversions,
    });
}

test "TIGER-1863 the method values of one go file take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .go,
        .path = "methods.go",
        .source_of = go_methods,
    });
}

test "TIGER-1863 the path calls of one rust file take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .rust,
        .path = "functions.rs",
        .source_of = rust_functions,
    });

    try testing.expect_linear(&.{
        .code = "TS001",
        .count = 500,
        .language = .rust,
        .path = "methods.rs",
        .source_of = rust_methods,
    });
}

fn go_aliases(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package sample\n\nfunc walk(n int) {\n");

    for (0..count) |index| {
        try source.print(gpa, "\tagain{d} := walk\n\tagain{d}(n - 1)\n", .{ index, index });
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

fn go_methods(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package sample\n\n");

    for (0..count) |index| {
        try source.print(gpa, "func (n *Node) step{d}() {{\n", .{index});
        try source.print(gpa, "\tagain := n.next.step{d}\n\tagain()\n}}\n\n", .{index + 1});
    }

    try source.print(gpa, "func (n *Node) step{d}() {{}}\n\n", .{count});
    try source.appendSlice(gpa, "type Node struct{ next *Node }\n");

    return source.toOwnedSlice(gpa);
}

fn javascript_members(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "const held = {};\n");

    for (0..count) |index| {
        try source.print(gpa, "held.f{d} = function () {{\n    return 1;\n}};\n", .{index});
    }

    for (0..count) |index| {
        try source.print(gpa, "function g{d}() {{\n", .{index});
        try source.print(gpa, "    return held.f{d}();\n}}\n", .{index});
    }

    return source.toOwnedSlice(gpa);
}

fn odin_groups(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(
        gpa,
        "package sample\n\nshow :: proc{show_int, show_text}\n\n" ++
            "show_int :: proc(value: int) {}\n\nshow_text :: proc(value: string) {}\n\n" ++
            "Row :: struct {\n",
    );

    for (0..count) |index| try source.print(gpa, "    cell{d}: int,\n", .{index});

    try source.appendSlice(gpa, "}\n\nwalk :: proc(row: Row) {\n");

    for (0..count) |index| try source.print(gpa, "    show(row.cell{d})\n", .{index});

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

fn python_calls(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    for (0..count) |index| {
        try source.print(gpa, "class Held{d}:\n    def size(self) -> int:\n", .{index});
        try source.appendSlice(gpa, "        return 1\n\n\n");
    }

    try source.appendSlice(gpa, "def run(first: Other):\n");

    for (0..count) |index| {
        try source.print(gpa, "    kept{d} = 1 + first.size()\n", .{index});
    }

    return source.toOwnedSlice(gpa);
}

fn rust_conversions(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(
        gpa,
        "pub struct Step(u32);\n\npub struct Total(u32);\n\n" ++
            "impl From<Step> for Total {\n    fn from(step: Step) -> Total {\n" ++
            "        Total(step.0)\n    }\n}\n\n" ++
            "impl From<u8> for Total {\n    fn from(step: u8) -> Total {\n" ++
            "        Total(step.into())\n    }\n}\n",
    );

    for (0..count) |index| {
        try source.print(gpa, "\nfn made{d}(step: Step) -> Total {{\n", .{index});
        try source.print(gpa, "    let next = Step(step.0 + {d});\n", .{index});
        try source.appendSlice(gpa, "    Total::from(next)\n}\n");
    }

    return source.toOwnedSlice(gpa);
}

fn rust_functions(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    for (0..count) |index| {
        try source.print(gpa, "fn step{d}() {{\n", .{index});
        try source.print(gpa, "    crate::step{d}();\n}}\n\n", .{index + 1});
    }

    try source.print(gpa, "fn step{d}() {{}}\n", .{count});

    return source.toOwnedSlice(gpa);
}

fn rust_methods(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "pub struct Table;\n\nimpl Table {\n");

    for (0..count) |index| {
        try source.print(gpa, "    fn step{d}(&self) {{\n", .{index});
        try source.print(gpa, "        Self::step{d}(self);\n    }}\n\n", .{index + 1});
    }

    try source.print(gpa, "    fn step{d}(&self) {{}}\n}}\n", .{count});

    return source.toOwnedSlice(gpa);
}

fn typescript_local(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(
        gpa,
        "class P {\n    size(): number {\n        return 1;\n    }\n}\n" ++
            "function f() {\n    let held = new P();\n",
    );

    for (0..count) |_| {
        try source.appendSlice(gpa, "    held = new P();\n    held.size();\n");
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

fn zig_local(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(
        gpa,
        "const P = struct {\n    fn size(held: *const P) u32 {\n" ++
            "        _ = held;\n        return 1;\n    }\n};\n" ++
            "fn f() void {\n    var held: P = .{};\n",
    );

    for (0..count) |_| {
        try source.appendSlice(gpa, "    held = .{};\n    _ = held.size();\n");
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

fn zig_methods(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "const P = struct {\n");

    for (0..count) |index| {
        try source.print(gpa, "    fn step{d}(held: *const P) u32 {{\n", .{index});
        try source.print(gpa, "        return held.step{d}();\n    }}\n", .{index + 1});
    }

    try source.print(gpa, "    fn step{d}(_: *const P) u32 {{\n", .{count});
    try source.appendSlice(gpa, "        return 1;\n    }\n};\n");

    return source.toOwnedSlice(gpa);
}
