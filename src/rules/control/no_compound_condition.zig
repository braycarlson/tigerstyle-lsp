const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Compound conditions that evaluate multiple booleans make it difficult " ++
                "for the reader to verify that all cases are handled. Split compound conditions " ++
                "into simple conditions using nested `if/else` branches. Split complex " ++
                "`else if` chains into `else { if { } }` trees.\"",
        },
    },
    .code = "TS023",
    .default_on = true,
    .description = "A condition evaluates one boolean, because a compound condition hides which " ++
        "cases are handled; split it into nested branches.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-compound-condition",
    .severity = .warning,
    .summary = "Split a compound condition into simple conditions using nested branches",
    .url = "",
};

const brace_words = [_][]const u8{ "{", "}" };
const case_word = "case";
const chain_keyword = "elif";
const comptime_word = "comptime";
const for_word = "for";
const header_scan_max: u32 = 512;
const implementation_word = "impl";
const iteration_words = [_][]const u8{ "in", "of", "range" };

pub fn run(context: *const Context, sink: *Sink) void {
    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        if (!opens_a_condition(context, index)) continue;
        if (control.opens_a_do_loop(context, index)) continue;

        const condition = label_of(context, index, control.condition_of(context, index));
        if (condition.start >= condition.end) continue;

        const inside = group_inside(context, condition);
        const operator = control.compound_operator(context, inside) orelse continue;

        assert(operator >= condition.start);
        assert(operator < condition.end);

        const anchor = control.significant_after(context, condition.start) orelse condition.start;

        sink.report(
            support.literal_span(context, anchor),
            "the condition combines booleans; split it into nested branches",
        );
    }
}

fn label_of(context: *const Context, index: u32, condition: TokenRange) TokenRange {
    assert(index < context.tokens.len);
    assert(condition.end <= context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), case_word)) return condition;

    const colon = control.header_colon(context, condition) orelse {
        return condition;
    };

    assert(colon >= condition.start);

    return .{ .end = colon, .start = condition.start };
}

fn opens_a_condition(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    const keyword = switch (token.kind) {
        .keyword => |keyword| keyword,
        else => return false,
    };

    assert(token.kind == .keyword);

    const text = context.text(token);

    return switch (keyword) {
        .branch => true,
        .loop => opens_a_loop(context, index),
        .branch_else => std.mem.eql(u8, text, chain_keyword),
        .match, .other => std.mem.eql(u8, text, case_word),
        else => false,
    };
}

fn opens_a_loop(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.loop));

    if (walks_a_collection(context, index)) return false;
    return !names_a_type(context, index);
}

fn names_a_type(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (context.front.language != .rust) return false;
    if (!std.mem.eql(u8, context.text(tokens[index]), for_word)) return false;

    if (index + 1 < tokens.len) {
        if (tokens[index + 1].is_punctuation(.less)) return true;
    }

    var cursor = index;

    for (0..@min(index, header_scan_max)) |_| {
        cursor -= 1;

        const token = tokens[cursor];
        const text = context.text(token);

        if (token.kind == .block_start) return false;
        if (token.kind == .block_end) return false;
        if (token.is_punctuation(.semicolon)) return false;
        if (scan.word_in(&brace_words, text)) return false;
        if (std.mem.eql(u8, text, implementation_word)) return true;
    }

    return false;
}

fn walks_a_collection(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.is_keyword(.loop));

    if (!std.mem.eql(u8, context.text(token), for_word)) return false;
    if (control.clauses(context, index) != null) return false;

    const header = control.header_range(context, index);

    assert(header.start <= header.end);
    assert(header.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[header.start..header.end]) |held| {
        if (held.opens_a_group_or_block()) depth += 1;
        if (held.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!held.is_keyword(.other)) continue;
        if (scan.word_in(&iteration_words, context.text(held))) return true;
    }

    return false;
}

fn group_inside(context: *const Context, condition: TokenRange) TokenRange {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var inside = condition;

    for (0..condition.end - condition.start) |_| {
        const group = group_wrapping(context, inside) orelse break;

        assert(group.start > inside.start);
        assert(group.end < inside.end);

        inside = group;
    }

    assert(inside.start >= condition.start);
    assert(inside.end <= condition.end);

    return inside;
}

fn group_wrapping(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const closed = stream.significant_previous(context.tokens, range.end) orelse return null;
    if (closed < range.start) return null;
    if (!context.tokens[closed].is_punctuation(.paren_close)) return null;

    const open = context.pairs.partner_of(closed) orelse return null;

    assert(open < closed);

    if (open < range.start) return null;

    for (context.tokens[range.start..open]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.bang)) continue;
        if (!forces_evaluation(context, token)) return null;
    }

    return .{ .end = closed, .start = open + 1 };
}

fn forces_evaluation(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .zig) return false;
    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), comptime_word);
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a compound condition is reported once" {
    try expect_count(.rust, "fn f() {\n    if a && b || c {\n    }\n}\n", 1);
}

test "a python mixed condition is reported" {
    try expect_count(.python, "def f():\n    if a and b or c:\n        pass\n", 1);
}

test "a single operator condition is reported" {
    try expect_count(.python, "def f():\n    if a and b:\n        pass\n", 1);
}

test "a parenthesized inner half still leaves a compound condition" {
    try expect_count(.rust, "fn f() {\n    if (a && b) || c {\n    }\n}\n", 1);
}

test "a simple condition is quiet" {
    const source = "fn f() {\n    if a {\n    }\n\n    while b {\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a conjunction inside a call belongs to the call" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    if any(a && b) {\n    }\n}\n");
}

test "a braceless javascript condition is scanned" {
    const source = "function f(a, b) {\n    if (a && b) return 1;\n    return 0;\n}\n";

    try expect_count(.javascript, source, 1);
}

test "a zig expression condition is scanned" {
    const source = "fn f(a: bool, b: bool) u32 {\n    const v = if (a and b) 1 else 2;\n" ++
        "return v;\n}\n";

    try expect_count(.zig, source, 1);
}

test "an odin case label ends at its colon" {
    const source = "package p\n\nf :: proc(op: Op) -> bool {\n\tswitch op.kind {\n" ++
        "\tcase .A, .B:\n\t\treturn op.kind == .REGISTER && op.reg > 0\n" ++
        "\tcase .C:\n\t\treturn false\n\t}\n\treturn true\n}\n" ++
        "\ng :: proc(a: bool, b: bool) -> bool {\n\tswitch {\n\tcase a && b:\n" ++
        "\t\treturn true\n\t}\n\treturn false\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 15, 7 }});
}

test "a go case label is a condition" {
    const source = "package main\n\nfunc f(a bool, b bool) {\n\tswitch {\n\tcase a && b:\n" ++
        "\t\treturn\n\t}\n}\n";

    try expect_count(.go, source, 1);
}

test "a matches guard ends at the closing parenthesis" {
    const simple = "fn work(kind: Kind, ordered: bool, other: bool) -> bool {\n    let same = " ++
        "matches!(\n        kind,\n        Kind::List { .. } if ordered\n    );\n    " ++
        "let next = other || ordered;\n\n    same && next\n}\n";

    const compound = "fn work(kind: Kind, ordered: bool, other: bool) -> bool {\n    " ++
        "matches!(kind, Kind::List { .. } if ordered || other)\n}\n";

    try testing.expect_quiet(@This(), .rust, simple);
    try expect_count(.rust, compound, 1);
}

test "a rust match guard is a condition" {
    const source = "fn f(v: Option<u32>, a: bool, b: bool) {\n    match v {\n" ++
        "Some(x) if a && b => g(x),\n        _ => {}\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a python elif is a condition" {
    const source = "def f(a, b, c):\n    if c:\n        pass\n    elif a or b:\n        pass\n";

    try expect_count(.python, source, 1);
}

test "a python single line branch body is not its condition" {
    try testing.expect_quiet(@This(), .python, "def f(a, x, y):\n    if a: return x or y\n");
}

test "a condition opening with a format string spans the whole string" {
    const source = "def f(idx, alias, consecutive):\n    if f'%{idx}' in alias and not " ++
        "consecutive:\n        pass\n";

    try testing.expect_spans(@This(), .python, source, &.{.{ 39, 48 }});
}

test "a python comprehension filter is reported once" {
    const source = "def f(items, a, b):\n    return [x for x in items if a and b]\n";

    try expect_count(.python, source, 1);
}

test "a for that walks a collection holds no condition" {
    const python = "def f(a, b):\n    for x in a or b:\n        pass\n";
    const javascript = "function f(a, b) {\n    for (const x of a || b) {\n    }\n}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .javascript, javascript);
}

test "a three clause for still reads its middle clause" {
    const source = "function f(n, ok) {\n    for (let i = 0; i < n && ok; i++) {\n    }\n}\n";

    try expect_count(.javascript, source, 1);
}

test "a negated group is read inside" {
    const python = "def f(a, b):\n    if not (a and b):\n        pass\n";
    const rust = "fn f() {\n    if !(a && b) {\n    }\n}\n";

    try expect_count(.python, python, 1);
    try expect_count(.rust, rust, 1);
}

test "a doubled group is read inside" {
    try expect_count(.python, "def f(a, b):\n    if ((a or b)):\n        pass\n", 1);
}

test "a negated group that does not span the condition stays opaque" {
    const source = "def f(text):\n    if not (text or '').strip():\n        pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a negated call keeps its arguments" {
    const source = "def f(a, b):\n    if not g(a and b):\n        pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a rust for inside a type is no loop header" {
    const sources = [_][]const u8{
        "impl<P> Factory for &&&Wrapper<P> {\n    fn build(&self) {}\n}\n",
        "unsafe impl<T> Send for &&Held<T> {}\n",
        "fn apply<F>(f: F)\nwhere\n    F: for<'a> Fn(&'a u8) -> &&'a u8,\n{\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .rust, source);
    }
}

test "a condition inside a trait implementation still reports" {
    const source = "impl Factory for &&Wrapper {\n    fn build(&self, a: bool, b: bool) {\n" ++
        "        if a && b {\n        }\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a zig condition followed by an enum or anonymous literal is scanned" {
    const returned = "fn f(a: bool, b: bool) E {\n    return if (a and b) .x else .y;\n}\n";

    const literals = "fn f(a: bool, b: bool) void {\n    call(if (a and b) .x else .y);\n" ++
        "    const v = if (a and b) &.{} else 1;\n    const w = if (a and b) .{} else 1;\n" ++
        "    _ = v;\n    _ = w;\n}\n";

    try expect_count(.zig, returned, 1);
    try expect_count(.zig, literals, 3);
}

test "a zig comptime group is read inside" {
    const source = "fn f(a: bool, b: bool) void {\n    if (comptime !(a or b)) work();\n" ++
        "    if (comptime (a or b)) work();\n    if (comptime !(a)) work();\n}\n";

    try expect_count(.zig, source, 2);
}

test "a python format string field is a nesting of its own" {
    const whole = "def f(a, b):\n    if f\"{a and b}\":\n        pass\n";
    const inner = "def f(a, b, x, y):\n    if f\"{x if a and b else y}\":\n        pass\n";

    try testing.expect_quiet(@This(), .python, whole);
    try expect_count(.python, inner, 1);
}

test "a javascript template substitution is a nesting of its own" {
    const whole = "function f(a, b) {\n    if (`${a && b}`) {\n        run();\n    }\n}\n";

    const inner = "const text = `${(() => {\n    if (a && b) {\n        return 1;\n    }\n\n" ++
        "    return 2;\n})()}`;\n";

    try testing.expect_quiet(@This(), .javascript, whole);
    try testing.expect_anchors(@This(), .javascript, inner, &.{.{ 2, 9 }});
}

test "a python tuple not in or walrus condition is scanned" {
    const tuple_if = "def f(row, column, seen, ready):\n" ++
        "    if (row, column) not in seen and ready:\n        pass\n";

    const tuple_while = "def f(row, column, seen, ready):\n" ++
        "    while (row, column) not in seen and ready:\n        break\n";

    const walrus = "def f(queue):\n    if item := queue and queue.first:\n        return item\n";

    try expect_count(.python, tuple_if, 1);
    try expect_count(.python, tuple_while, 1);
    try expect_count(.python, walrus, 1);
}

test "a python condition opening with a comment anchors on the first condition token" {
    const source = "def f(first, second):\n    if (\n        # both are needed\n" ++
        "        first\n        and second\n    ):\n        pass\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 4, 9 }});
}

test "a javascript case label ends at its colon before any body statements" {
    const quiet = "function f(v, a, b) {\n    switch (v) {\n        case 1: f(); x = a && b;\n" ++
        "        case 2:\n            f();\n            return a || b;\n    }\n}\n";

    const compound = "function f(v, a, b) {\n    switch (v) {\n        case a && b: f(); g();\n" ++
        "        case (a) && (b): f(); break;\n        case a || b: work(); break;\n    }\n}\n";

    const ternary = "function f(v, c, a, b) {\n    switch (v) {\n" ++
        "        case c ? a : b: f(); g();\n    }\n}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .javascript, compound, &.{
        .{ 3, 14 },
        .{ 4, 14 },
        .{ 5, 14 },
    });
    try testing.expect_anchors(@This(), .typescript, compound, &.{
        .{ 3, 14 },
        .{ 4, 14 },
        .{ 5, 14 },
    });
    try testing.expect_quiet(@This(), .javascript, ternary);
}

test "a javascript logical assignment or nullish coalescing condition is quiet" {
    const source = "function f(a, b) {\n    if (a &&= b) f();\n    while (a ||= b) f();\n" ++
        "    if (a ??= b) f();\n    if (a ?? b) f();\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
    try testing.expect_quiet(@This(), .typescript, source);
}

test "a comment between a javascript keyword and its header does not hide the condition" {
    const source = "function f(a, b) {\n    if /* c */ (a && b) work();\n" ++
        "    while /* c */ (a && b) work();\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{ .{ 2, 17 }, .{ 3, 20 } });
    try testing.expect_anchors(@This(), .typescript, source, &.{ .{ 2, 17 }, .{ 3, 20 } });
}

test "a python comprehension filter ends at the next comprehension clause" {
    const multiple = "def f(items, xss, a, b, p):\n" ++
        "    one = [i for i in items if i if a or b]\n" ++
        "    two = [x for xs in xss if p for x in xs if a or b]\n" ++
        "    return one, two\n";

    const async_clause = "async def f(xss, a, b, p):\n" ++
        "    return [x for xs in xss if p async for x in xs if a or b]\n";

    const quiet = "def f(items, a, b):\n" ++
        "    return [i for i in items if a if b]\n";

    try testing.expect_anchors(@This(), .python, multiple, &.{ .{ 2, 37 }, .{ 3, 48 } });
    try testing.expect_anchors(@This(), .python, async_clause, &.{.{ 2, 55 }});
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a go or odin if init statement is not part of the condition" {
    const go_source = "package main\n\nfunc f(a bool, b bool, m map[string]bool) {\n" ++
        "\tif ok := a && b; ok {\n\t\treturn\n\t}\n" ++
        "\tif v, ok := m[\"k\"]; ok && v {\n\t\treturn\n\t}\n" ++
        "\tif (a && b); a || b {\n\t\treturn\n\t}\n}\n";

    const odin_source = "package main\n\nf :: proc(a: bool, b: bool, n: int) {\n" ++
        "\tif ok := a && b; ok {\n\t\treturn\n\t}\n" ++
        "\tif x := n; x > 0 && a {\n\t\treturn\n\t}\n}\n";

    try testing.expect_anchors(@This(), .go, go_source, &.{ .{ 7, 22 }, .{ 10, 15 } });
    try testing.expect_anchors(@This(), .odin, odin_source, &.{.{ 7, 13 }});
}

test "TIGER-1693 a brace inside a header does not end the condition" {
    const go =
        \\package p
        \\
        \\func f(a, c bool, p pair, val any) int {
        \\    if ch, ok := val.(chan struct{}); ok && ch != nil {
        \\        return 1
        \\    } else if fn := func() bool { return true }; fn() && a {
        \\        return 2
        \\    }
        \\    if x := []int{1, 2}; len(x) > 0 && a {
        \\        return 3
        \\    }
        \\    if p == (pair{1, 2}) && a {
        \\        return 4
        \\    }
        \\    if func() bool { return a }() && c {
        \\        return 5
        \\    }
        \\    for ok := func() bool { return a }; ok() && c; {
        \\        return 6
        \\    }
        \\    if x := (pair{1, 2}); x.a > 0 {
        \\        return 7
        \\    }
        \\    return 0
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\f :: proc(a: bool, p: Pair, n: int, data: []u8) -> int {
        \\    if p := (Pair{a = 1}); p.a > 0 && a {
        \\        return 1
        \\    }
        \\    if fn := proc() -> bool { return true }; fn() && a do return 2
        \\    if p == (Pair{1, 2}) && a {
        \\        return 3
        \\    }
        \\    if p := (Pair{a = 1}); p.a > 0 {
        \\        return 4
        \\    }
        \\    return 0
        \\}
        \\
    ;

    const rust =
        \\fn f(a: bool, n: u32, p: Option<P>, q: P) -> u32 {
        \\    if let Some(P { x, y }) = p && x > y { return 1; }
        \\    if let P { x, y } = q && x > y { return 2; }
        \\    if { a } && n > 1 { return 3; }
        \\    if match n { 1 => true, _ => false } && a { return 4; }
        \\    if { a } { return 5; }
        \\    0
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go, &.{
        .{ 4, 39 },
        .{ 6, 50 },
        .{ 9, 26 },
        .{ 12, 8 },
        .{ 15, 8 },
        .{ 18, 41 },
    });
    try testing.expect_anchors(@This(), .odin, odin, &.{ .{ 4, 28 }, .{ 7, 46 }, .{ 8, 8 } });
    try testing.expect_anchors(@This(), .rust, rust, &.{
        .{ 2, 8 },
        .{ 3, 8 },
        .{ 4, 8 },
        .{ 5, 8 },
    });
}

test "TIGER-1693 a header ends at a token that its own statement holds" {
    const go =
        \\package p
        \\
        \\func f(p, q, r bool) (ok bool) {
        \\    if p {
        \\        ok = q && r
        \\    }else if q {
        \\        ok = p && r
        \\    }else {
        \\        ok = r
        \\    }
        \\    return ok
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\Kind :: enum { A, B }
        \\
        \\chosen :: proc(p, q, r: bool) -> int {
        \\    x := 1 if proc() -> bool { return true }() && q else 2
        \\    y := 1 if p else int(q && r)
        \\    return x + y
        \\}
        \\
        \\grouped :: proc(held: map[int]bool, kind: Kind, kinds: bit_set[Kind], p: bool) -> int {
        \\    if (held[1]) or_else false && p { return 1 }
        \\    if (kind) not_in kinds && p { return 2 }
        \\    if (kind) in kinds { return int(p && held[2]) }
        \\    return 0
        \\}
        \\
    ;

    const rust =
        \\fn f(a: bool, x: u32, p: bool, q: bool, r: bool) -> bool {
        \\    if a {
        \\        match x {
        \\            1 if p => q && r,
        \\            2 if p && q => r,
        \\            _ => { q && r }
        \\        }
        \\    } else {
        \\        r && q
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_anchors(@This(), .odin, odin, &.{ .{ 6, 15 }, .{ 12, 8 }, .{ 13, 8 } });
    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 5, 18 }});
}

test "TIGER-1693 a header ends in front of its own body and no other" {
    const go =
        \\package p
        \\
        \\func use(held bool) {}
        \\
        \\func f(a, b, c, do bool, x int) int {
        \\    if a {
        \\        use(b && c)
        \\    } else {
        \\        use(c)
        \\    }
        \\    if do && a {
        \\        return 1
        \\    }
        \\    for i := 0; /* both */ i < x && a; i++ {
        \\        use(b)
        \\    }
        \\outer:
        \\    for i := 0; i < x && a; i++ {
        \\        continue outer
        \\    }
        \\    switch y := []int{1, 2}; {
        \\    case a && b:
        \\        return y[0]
        \\    }
        \\    for range 3 {
        \\        use(a && b)
        \\    }
        \\    return 0
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\use :: proc(held: bool) {}
        \\
        \\f :: proc(a, b, c: bool, x: int) -> int {
        \\    if a {
        \\        use(b && c)
        \\    } else {
        \\        use(c)
        \\    }
        \\    outer: for i := 0; i < x && a; i += 1 {
        \\        continue outer
        \\    }
        \\    for i := 0; /* both */ i < x && a; i += 1 {
        \\        use(b)
        \\    }
        \\    if a do return 1 if b && c else 2
        \\    if x == (1 if a && b else 2) {
        \\        return 3
        \\    }
        \\    if a {
        \\        return 6 if b && c else 7
        \\    }
        \\    switch y := (1 if a && b else 2); y {
        \\    case 1: return 1
        \\    }
        \\    if x == (1 if a else 2) && b {
        \\        return 8
        \\    }
        \\    return 4 if a && b else 5
        \\}
        \\
    ;

    const rust =
        \\fn used(_held: bool) {}
        \\
        \\fn f(a: bool, b: bool, c: bool, x: usize) -> usize {
        \\    if a {
        \\        used(b && c);
        \\    } else {
        \\        used(c);
        \\    }
        \\    'outer: while x > 1 && a {
        \\        break 'outer;
        \\    }
        \\    while /* both */ x > 1 && a {
        \\        break;
        \\    }
        \\    match x { 1 if a && b => 1, _ => 2 }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go, &.{
        .{ 11, 8 },
        .{ 14, 28 },
        .{ 18, 17 },
        .{ 22, 10 },
    });

    try testing.expect_anchors(@This(), .odin, odin, &.{
        .{ 11, 24 },
        .{ 14, 28 },
        .{ 17, 25 },
        .{ 18, 19 },
        .{ 22, 21 },
        .{ 24, 23 },
        .{ 27, 8 },
        .{ 30, 17 },
    });

    try testing.expect_anchors(@This(), .rust, rust, &.{
        .{ 9, 19 },
        .{ 12, 22 },
        .{ 15, 20 },
    });
}

test "TIGER-1693 a line break separates the clauses of a go header" {
    const source =
        \\package p
        \\
        \\func g(a, b bool, n int) int {
        \\    if x, ok := f()
        \\    x > 3 && ok {
        \\        return 1
        \\    }
        \\    if ok := a && b
        \\    ok {
        \\        return 2
        \\    }
        \\    if x := n /* a
        \\    */ x > 3 && a {
        \\        return 3
        \\    }
        \\    for i := 0
        \\    i < n && a
        \\    i++ {
        \\        n--
        \\    }
        \\    if x := n
        \\    (x > 3) {
        \\        return 4
        \\    }
        \\    for {
        \\        n++
        \\        if f()/* a
        \\        */ n >= 4096 {
        \\            break
        \\        }
        \\    }
        \\    return n
        \\}
        \\
        \\func f() (int, bool) { return 1, true }
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{ .{ 5, 5 }, .{ 13, 8 }, .{ 17, 5 } });
}

test "TIGER-1693 a bitwise or after a group continues the header" {
    const go = "package p\n\nfunc f(a bool, n int) {\n    if (n) | 1 == 3 && a {\n    }\n}\n";
    const odin = "package p\n\nf :: proc(a: bool, n: int) {\n    if (n) | 1 == 3 && a {}\n}\n";
    const python = "def f(a, n):\n    if (n) | 1 == 3 and a:\n        pass\n";
    const rust = "fn f(a: bool, n: u32) {\n    if (n) | 1 == 3 && a {}\n}\n";

    try testing.expect_anchors(@This(), .go, go, &.{.{ 4, 8 }});
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 4, 8 }});
    try testing.expect_anchors(@This(), .python, python, &.{.{ 2, 8 }});
    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 2, 8 }});
}

test "a javascript case label holding braces or a ternary ends at its colon" {
    const source_javascript = "function run(v, a, b, c, d, x) {\n" ++
        "    switch (v) { case x.y({ k: c }) && b: f(); break; }\n" ++
        "    switch (v) { case check(() => { return c; }) && b: f(); break; }\n" ++
        "    switch (v) { case a ? b : c && d: f(); break; }\n" ++
        "    switch (v) { case c && d ? 1 : 2: f(); break; }\n" ++
        "    switch (v) { case ({ k: c }).k && b: f(); break; }\n" ++
        "    switch (v) { case { k: a }.k && b: f(); break; }\n" ++
        "    switch (v) { case (a ? b : c && d): f(); break; }\n" ++
        "}\n";

    const source_typescript = "function run(v: unknown, a: unknown, b: boolean) {\n" ++
        "    switch (v) { case (a as { k: boolean }).k && b: f(); break; }\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .javascript, source_javascript, &.{
        .{ 2, 23 },
        .{ 3, 23 },
        .{ 4, 23 },
        .{ 5, 23 },
        .{ 6, 23 },
        .{ 7, 23 },
        .{ 8, 24 },
    });
    try testing.expect_anchors(@This(), .typescript, source_typescript, &.{.{ 2, 23 }});
}
