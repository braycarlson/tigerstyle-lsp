const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const View = scylla.View;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Compound conditions that evaluate multiple booleans make it difficult " ++
                "for the reader to verify that all cases are handled. Split compound conditions " ++
                "into simple conditions using nested `if/else` branches. Split complex " ++
                "`else if` chains into `else { if { } }` trees. This makes the branches and " ++
                "cases clear.\"",
        },
    },
    .code = "TS039",
    .default_on = true,
    .description = "A chain of else-if branches is split into a tree, so every case stays visible.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "else-if-chain",
    .severity = .warning,
    .summary = "Split an `else if` chain into a tree",
    .url = "",
};

const capture_lookbehind_max: u32 = 8;
const else_word = "else";
const group_depth_max: u32 = 64;
const if_word = "if";

pub fn run(context: *const Context, sink: *Sink) void {
    var branches = context.views(.branch);
    const allowed = context.settings.thresholds.else_if_chain_max;

    for (0..branches.remaining) |_| {
        const branch = branches.next() orelse break;

        assert(branch.category() == .branch);

        if (!opens_a_branch(context, branch)) continue;
        if (continues_a_chain(context, branch)) continue;

        const count = chain_of(context, branch);
        if (count <= allowed) continue;

        assert(count > 1);

        sink.report_formatted(
            branch.span(),
            "the chain runs {d} branches, over the {d} allowed; split it into a tree",
            .{ count, allowed },
        );
    }
}

fn opens_a_branch(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);

    if (is_a_conditional(branch)) return true;

    var positions = branch.positions();
    const position = positions.next() orelse return false;

    assert(position < context.front.tokens().len);

    return context.front_token(position).is_keyword(.branch);
}

fn is_a_conditional(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .javascript => |held| held.kind() == .ternary_expression,
        .odin => |held| held.kind() == .ternary_expression,
        .python => |held| held.kind() == .if_exp,
        .go, .rust, .zig => false,
    };
}

fn continues_a_chain(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);

    const enclosing = outside_groups(branch) orelse return false;

    if (enclosing.category() == .branch) {
        return links_to(context, .{ .holder = enclosing, .wanted = branch });
    }

    if (enclosing.category() != .block) return false;
    if (braced(context, enclosing)) return false;

    const grandparent = enclosing.parent() orelse return false;

    assert(grandparent.index() < enclosing.index());

    if (grandparent.category() != .branch) return false;
    return links_to(context, .{ .holder = grandparent, .wanted = branch });
}

fn links_to(context: *const Context, options: struct { holder: View, wanted: View }) bool {
    assert(options.holder.category() == .branch);
    assert(options.wanted.index() > options.holder.index());

    if (alternative_of(options.holder)) |alternative| {
        if (alternative.index() == options.wanted.index()) return true;
    }

    const statement = options.holder.as_statement() orelse return false;
    var clauses = statement.clauses();

    for (0..clauses.count()) |_| {
        const clause = clauses.next() orelse break;
        const link = clause_link(context, clause) orelse continue;
        if (link.index() == options.wanted.index()) return true;
    }

    return false;
}

fn outside_groups(branch: View) ?View {
    assert(branch.category() == .branch);

    var enclosing = branch.parent() orelse return null;

    for (0..group_depth_max) |_| {
        if (!is_a_group(enclosing)) return enclosing;

        enclosing = enclosing.parent() orelse return null;
    }

    return null;
}

fn alternative_of(view: View) ?View {
    assert(view.index() < view.node_count());

    if (!is_a_conditional(view)) return null;

    const children = view.children();
    const last = children.last() orelse return null;
    const inner = inside_groups(last) orelse return null;
    if (!is_a_conditional(inner)) return null;

    assert(inner.index() > view.index());

    return inner;
}

fn inside_groups(view: View) ?View {
    assert(view.index() < view.node_count());

    var current = view;

    for (0..group_depth_max) |_| {
        if (!is_a_group(current)) return current;

        var children = current.children();
        const only = children.next() orelse return null;
        if (children.next() != null) return null;

        assert(only.index() > current.index());

        current = only;
    }

    return null;
}

fn is_a_group(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .javascript => |held| held.kind() == .parenthesized_expression,
        .odin => |held| held.kind() == .parenthesized_expression,
        .python => |held| held.kind() == .parenthesized,
        .go, .rust, .zig => false,
    };
}

fn braced(context: *const Context, block: View) bool {
    assert(block.category() == .block);
    assert(block.index() < context.front.node_count());

    var positions = block.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse return false;
        if (context.front_token(position).kind == .block_start) return true;
    }

    return false;
}

fn chain_of(context: *const Context, branch: View) u32 {
    assert(branch.category() == .branch);

    var branches: u32 = 1;
    var current = branch;

    for (0..context.front.node_count()) |_| {
        var next = alternative_of(current);

        if (next != null) branches += 1;

        if (current.as_statement()) |statement| {
            var clauses = statement.clauses();

            for (0..clauses.count()) |_| {
                const clause = clauses.next() orelse break;
                const link = clause_link(context, clause) orelse continue;

                branches += 1;
                next = link;
            }
        }

        current = next orelse break;
    }

    assert(branches >= 1);

    return branches;
}

fn clause_link(context: *const Context, clause: View) ?View {
    assert(clause.index() < clause.node_count());

    if (clause.category() == .branch) {
        if (!links_a_branch(context, clause)) return null;
        return clause;
    }

    if (clause.category() != .block) return null;

    if (arms_open_with_else(context)) {
        if (!follows_an_else(context, clause)) return null;
    }

    return else_if_inside(context, clause);
}

fn arms_open_with_else(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.conventions.arms_open_with_else) return true;

    return switch (context.front.language) {
        .javascript, .typescript => true,
        else => false,
    };
}

fn links_a_branch(context: *const Context, clause: View) bool {
    assert(clause.category() == .branch);

    if (!arms_open_with_else(context)) return true;

    const first = context.lexer_index_from(clause.span().offset);
    if (first >= context.tokens.len) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[first]), if_word)) return true;
    return follows_an_else(context, clause);
}

fn follows_an_else(context: *const Context, clause: View) bool {
    assert(clause.span().end() <= context.source.len);

    const tokens = context.tokens;
    const first = context.lexer_index_from(clause.span().offset);

    assert(first <= tokens.len);

    if (first < tokens.len) {
        if (std.mem.eql(u8, context.text(tokens[first]), else_word)) return true;
    }

    var index = context.significant_before(first) orelse return false;

    if (control.captures(context, index)) {
        const opening = capture_opening(context, index) orelse return false;

        index = context.significant_before(opening) orelse return false;
    }

    assert(index < first);

    const before = context.text(tokens[index]);
    if (std.mem.eql(u8, before, else_word)) return true;
    if (!tokens[index].is_punctuation(.colon)) return false;
    if (index == 0) return false;
    return std.mem.eql(u8, context.text(tokens[index - 1]), else_word);
}

fn capture_opening(context: *const Context, closing: u32) ?u32 {
    assert(closing < context.tokens.len);
    assert(control.captures(context, closing));

    var cursor = closing;

    for (0..capture_lookbehind_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        assert(cursor < closing);

        if (control.captures(context, cursor)) return cursor;
    }

    return null;
}

fn else_if_inside(context: *const Context, clause: View) ?View {
    assert(clause.category() == .block);

    var children = clause.children();
    const only = children.next() orelse return null;

    if (children.next() != null) return null;
    if (only.category() != .branch) return null;
    if (braced(context, clause)) return null;

    assert(only.index() > clause.index());

    return only;
}

test "an if that is the body of an arm is not an arm" {
    const source = "fn f(a: u32, b: u32, c: u32) u32 {\n    return if (a == 1)\n        1\n" ++
        "    else if (a == 2)\n        if (b == 1)\n            2\n        else\n            3\n" ++
        "    else if (c == 1)\n        4\n    else\n        5;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a fourth conditioned arm of an expression chain still reports" {
    const source = "fn f(a: u32) u32 {\n    return if (a == 1)\n        1\n" ++
        "    else if (a == 2)\n        2\n    else if (a == 3)\n        3\n" ++
        "    else if (a == 4)\n        4\n    else\n        5;\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a bare else does not raise the chain allowance" {
    const source = "fn f(value: u32) u32 {\n    if (value == 1) {\n        return 1;\n" ++
        "} else if (value == 2) {\n        return 2;\n" ++
        "} else if (value == 3) {\n        return 3;\n" ++
        "} else if (value == 4) {\n        return 4;\n" ++
        "} else {\n        return 0;\n    }\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "4 branches") != null);
}

test "three conditioned arms and an else fit the chain" {
    const source = "fn f(value: u32) u32 {\n    if (value == 1) {\n        return 1;\n" ++
        "} else if (value == 2) {\n        return 2;\n" ++
        "} else if (value == 3) {\n        return 3;\n" ++
        "} else {\n        return 0;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a fifth conditioned link overruns the chain" {
    const source = "fn f(value: u32) u32 {\n    if (value == 1) {\n        return 1;\n" ++
        "} else if (value == 2) {\n        return 2;\n" ++
        "} else if (value == 3) {\n        return 3;\n" ++
        "} else if (value == 4) {\n        return 4;\n" ++
        "} else if (value == 5) {\n        return 5;\n" ++
        "} else {\n        return 0;\n    }\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "5 branches") != null);
}

fn expect_chain(
    language: Language,
    options: *const struct { branches: []const u8, source: []const u8 },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.branches.len > 0);

    var findings = try testing.analyze(@This(), language, options.source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), options.branches) != null);
}

test "a zig else with an error capture links the if after it" {
    const source = "fn use(v: u32) void {\n    _ = v;\n}\n\nfn work() void {}\n\n" ++
        "fn chained(m: anyerror!u32) void {\n    if (m) |v| {\n        use(v);\n" ++
        "    } else |err| if (err == " ++ "error.A) {\n        work();\n" ++
        "    } else if (err == " ++ "error.B) {\n        work();\n" ++
        "    } else if (err == " ++ "error.C) {\n        work();\n    }\n}\n";

    try expect_chain(.zig, &.{ .branches = "4 branches", .source = source });
}

test "a chain that opens a zig switch prong is a head" {
    const expression = "fn prong(a: u32, g: u32) u32 {\n    return switch (a) {\n" ++
        "        0 => if (g == 0) 1 else if (g == 1) 2 else if (g == 2) 3 else if (g == 3) 4 " ++
        "else 5,\n        else => 0,\n    };\n}\n";

    const statement = "fn statement_prong(a: u32, g: *u32) void {\n    switch (a) {\n" ++
        "        0 => if (g.* == 0) {\n            g.* = 1;\n" ++
        "        } else if (g.* == 1) {\n            g.* = 2;\n" ++
        "        } else if (g.* == 2) {\n            g.* = 3;\n" ++
        "        } else if (g.* == 3) {\n            g.* = 4;\n        },\n" ++
        "        else => {},\n    }\n}\n";

    try expect_chain(.zig, &.{ .branches = "4 branches", .source = expression });
    try expect_chain(.zig, &.{ .branches = "4 branches", .source = statement });
}

test "a chain that is the unbraced body of a zig if is a head" {
    const source = "fn unbraced(x: bool, g: *u32) void {\n    if (x) if (g.* == 0) {\n" ++
        "        g.* = 1;\n    } else if (g.* == 1) {\n        g.* = 2;\n" ++
        "    } else if (g.* == 2) {\n        g.* = 3;\n" ++
        "    } else if (g.* == 3) {\n        g.* = 4;\n    };\n}\n";

    try expect_chain(.zig, &.{ .branches = "4 branches", .source = source });
}

test "a chain inside a match arm, a case, or a then body is a head" {
    const rust = "fn f(a: u32, g: u32) -> u32 {\n    match a {\n" ++
        "        0 => if g == 0 { 1 } else if g == 1 { 2 } else if g == 2 { 3 } " ++
        "else if g == 3 { 4 } else { 5 },\n        _ => 0,\n    }\n}\n";

    const javascript = "function f(a, g) {\n    switch (a) {\n        case 0:\n" ++
        "            if (g === 0) {\n                return 1;\n" ++
        "            } else if (g === 1) {\n                return 2;\n" ++
        "            } else if (g === 2) {\n                return 3;\n" ++
        "            } else if (g === 3) {\n                return 4;\n            }\n" ++
        "            return 5;\n        default:\n            return 0;\n    }\n}\n";

    const python = "def f(x, g):\n    if x:\n        if g == 0:\n            return 1\n" ++
        "        elif g == 1:\n            return 2\n        elif g == 2:\n" ++
        "            return 3\n        elif g == 3:\n            return 4\n    return 0\n";

    const case = "def f(a, g):\n    match a:\n        case 0:\n            if g == 0:\n" ++
        "                return 1\n            elif g == 1:\n                return 2\n" ++
        "            elif g == 2:\n                return 3\n            elif g == 3:\n" ++
        "                return 4\n    return 0\n";

    try expect_chain(.rust, &.{ .branches = "4 branches", .source = rust });
    try expect_chain(.javascript, &.{ .branches = "4 branches", .source = javascript });
    try expect_chain(.python, &.{ .branches = "4 branches", .source = python });
    try expect_chain(.python, &.{ .branches = "4 branches", .source = case });
}

test "a python if inside an else block is a tree, not an arm" {
    const source = "def f(g):\n    if g == 0:\n        return 1\n    elif g == 1:\n" ++
        "        return 2\n    elif g == 2:\n        return 3\n    else:\n        if g == 3:\n" ++
        "            return 4\n        elif g == 4:\n            return 5\n" ++
        "        elif g == 5:\n            return 6\n    return 0\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python conditional expression chain counts its arms" {
    const source = "def f(b):\n    y = 1 if b == 1 else 2 if b == 2 else 3 if b == 3 " ++
        "else 4 if b == 4 else 5\n    return y\n";

    const fits = "def f(b):\n    y = 1 if b == 1 else 2 if b == 2 else 3 if b == 3 else 5\n" ++
        "    return y\n";

    try expect_chain(.python, &.{ .branches = "4 branches", .source = source });
    try testing.expect_quiet(@This(), .python, fits);
}

test "a parenthesised conditional in the else position continues the chain" {
    const python = "def f(b):\n    y = 1 if b == 1 else (2 if b == 2 else (3 if b == 3 " ++
        "else (4 if b == 4 else 5)))\n    return y\n";

    const javascript = "function f(b) {\n    return b === 1 ? 1 : (b === 2 ? 2 : " ++
        "(b === 3 ? 3 : (b === 4 ? 4 : 5)));\n}\n";

    try expect_chain(.python, &.{ .branches = "4 branches", .source = python });
    try expect_chain(.javascript, &.{ .branches = "4 branches", .source = javascript });
}

test "an odin conditional expression chain counts its arms" {
    const keyword = "package p\n\nf :: proc(b: int) -> int {\n" ++
        "    y := 1 if b == 1 else 2 if b == 2 else 3 if b == 3 else 4 if b == 4 else 5\n" ++
        "    return y\n}\n";

    const ternary = "package p\n\nf :: proc(b: int) -> int {\n" ++
        "    y := b == 1 ? 1 : b == 2 ? 2 : b == 3 ? 3 : b == 4 ? 4 : 5\n    return y\n}\n";

    try expect_chain(.odin, &.{ .branches = "4 branches", .source = keyword });
    try expect_chain(.odin, &.{ .branches = "4 branches", .source = ternary });
}

test "a javascript ternary chain counts its arms" {
    const source = "function f(b) {\n    return b === 1 ? 1 : b === 2 ? 2 : b === 3 ? 3 : " ++
        "b === 4 ? 4 : 5;\n}\n";

    const fits = "function f(b) {\n    return b === 1 ? 1 : b === 2 ? 2 : b === 3 ? 3 : 5;\n}\n";

    try expect_chain(.javascript, &.{ .branches = "4 branches", .source = source });
    try expect_chain(.typescript, &.{ .branches = "4 branches", .source = source });
    try testing.expect_quiet(@This(), .javascript, fits);
}

test "a javascript unbraced then-body if is a head of its own, not a chain arm" {
    const nested = "function f(a, b, c, d) {\n    if (a) if (b) if (c) if (d) x();\n}\n";

    const wrapped = "function f(e, a, b, c, d) {\n    if (e)\n" ++
        "        if (a) x(); else if (b) x(); else if (c) x(); else if (d) x();\n}\n";

    try testing.expect_quiet(@This(), .javascript, nested);
    try testing.expect_quiet(@This(), .typescript, nested);
    try testing.expect_anchors(@This(), .javascript, wrapped, &.{.{ 3, 9 }});
    try testing.expect_anchors(@This(), .typescript, wrapped, &.{.{ 3, 9 }});
    try expect_chain(.javascript, &.{ .branches = "4 branches", .source = wrapped });
}
