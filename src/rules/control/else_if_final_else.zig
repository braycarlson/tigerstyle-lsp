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
const Span = scylla.Span;
const View = scylla.View;

const ChainSummary = struct {
    count: u32,
    has_final_else: bool,
    last: View,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Again, consider whether a single `if` does not also need a matching " ++
                "`else` branch, to ensure that the positive and negative spaces are handled or " ++
                "asserted.\"",
        },
    },
    .code = "TS058",
    .default_on = false,
    .description = "An else-if chain ends with a final else so the remaining case is handled or " ++
        "rejected explicitly.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "else-if-final-else",
    .severity = .warning,
    .summary = "End an `else if` chain with a final `else`",
    .url = "",
};

const capture_lookbehind_max: u32 = 8;
const else_word = "else";
const group_depth_max: u32 = 64;
const if_word = "if";

pub fn run(context: *const Context, sink: *Sink) void {
    var branches = context.views(.branch);

    for (0..branches.remaining) |_| {
        const branch = branches.next() orelse break;

        assert(branch.category() == .branch);

        if (!opens_a_statement_branch(context, branch)) continue;
        if (continues_a_chain(context, branch)) continue;

        const summary = inspect_chain(context, branch);
        if (summary.count < 2) continue;
        if (summary.has_final_else) continue;

        sink.report(
            anchor_of(context, summary.last),
            "the else-if chain ends without a final else; handle or reject the remaining case",
        );
    }
}

fn inspect_chain(context: *const Context, head: View) ChainSummary {
    assert(head.category() == .branch);
    assert(head.span().end() <= context.source.len);

    var count: u32 = 1;
    var has_final_else = false;
    var current = head;

    for (0..context.front.node_count()) |_| {
        const statement = current.as_statement() orelse break;
        var clauses = statement.clauses();
        var next: ?View = null;

        for (0..clauses.count()) |_| {
            const clause = clauses.next() orelse break;

            if (clause_link(context, clause)) |link| {
                count += 1;
                next = link;
            } else if (is_plain_else_clause(context, clause)) {
                has_final_else = true;
            } else {}
        }

        if (next) |link| {
            current = link;

            continue;
        }

        if (!has_final_else) {
            if (has_trailing_else_token(context, current)) has_final_else = true;
        }

        break;
    }

    assert(count >= 1);

    return .{
        .count = count,
        .has_final_else = has_final_else,
        .last = current,
    };
}

fn opens_a_statement_branch(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);
    assert(branch.index() < branch.node_count());

    if (is_a_conditional(branch)) return false;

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

fn is_plain_else_clause(context: *const Context, clause: View) bool {
    assert(clause.index() < clause.node_count());
    assert(clause.span().end() <= context.source.len);

    if (clause.category() == .block) {
        if (arms_open_with_else(context)) return follows_an_else(context, clause);
        return true;
    }

    return follows_an_else(context, clause);
}

fn has_trailing_else_token(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    var positions = branch.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const token = context.front_token(position);
        if (!token.is_keyword(.branch_else)) continue;
        if (std.mem.eql(u8, context.text(token), else_word)) return true;
    }

    return false;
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

fn anchor_of(context: *const Context, branch: View) Span {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    const first = context.lexer_index_from(branch.span().offset);
    if (first < context.tokens.len) return context.tokens[first].span();
    return branch.span();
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

test "a zig else-if chain without a final else is reported" {
    const hanging = "fn f(kind: u32) u32 {\n    var total: u32 = 0;\n" ++
        "    if (kind == 1) {\n        total = 1;\n    } else if (kind == 2) {\n" ++
        "        total = 2;\n    }\n    return total;\n}\n";

    const closed = "fn f(kind: u32) u32 {\n    var total: u32 = 0;\n" ++
        "    if (kind == 1) {\n        total = 1;\n    } else if (kind == 2) {\n" ++
        "        total = 2;\n    } else {\n        total = 3;\n    }\n    return total;\n}\n";

    const single = "fn f(kind: u32) u32 {\n    var total: u32 = 0;\n" ++
        "    if (kind == 1) {\n        total = 1;\n    }\n    return total;\n}\n";

    try testing.expect_anchors(@This(), .zig, hanging, &.{.{ 5, 12 }});
    try testing.expect_quiet(@This(), .zig, closed);
    try testing.expect_quiet(@This(), .zig, single);
}

test "a python elif chain without a final else is reported" {
    const hanging = "def f(kind):\n    total = 0\n    if kind == 1:\n        total = 1\n" ++
        "    elif kind == 2:\n        total = 2\n    return total\n";

    const closed = "def f(kind):\n    total = 0\n    if kind == 1:\n        total = 1\n" ++
        "    elif kind == 2:\n        total = 2\n    else:\n        total = 3\n    return total\n";

    try testing.expect_anchors(@This(), .python, hanging, &.{.{ 5, 5 }});
    try testing.expect_quiet(@This(), .python, closed);
}

test "an exiting else-if chain reports while guard clauses stay quiet" {
    const python = "def f(kind):\n    if kind == 1:\n        return 1\n" ++
        "    elif kind == 2:\n        return 2\n    return 0\n";

    const python_tail_missing = "def f(kind):\n    if kind == 1:\n        return 1\n" ++
        "    elif kind == 2:\n        return 2\n";

    const python_guards = "def f(kind):\n    if kind == 1:\n        return 1\n" ++
        "    if kind == 2:\n        return 2\n    return 0\n";

    const zig_braced = "fn f(kind: u32) u32 {\n    if (kind == 1) {\n        return 1;\n" ++
        "    } else if (kind == 2) {\n        return 2;\n    }\n    return 0;\n}\n";

    const zig_braceless = "fn f(kind: u32) u32 {\n" ++
        "    if (kind == 1) return 1 else if (kind == 2) return 2;\n    return 0;\n}\n";

    const zig_guards = "fn f(kind: u32) u32 {\n    if (kind == 1) return 1;\n" ++
        "    if (kind == 2) return 2;\n    return 0;\n}\n";

    try expect_count(.python, python, 1);
    try expect_count(.python, python_tail_missing, 1);
    try testing.expect_quiet(@This(), .python, python_guards);
    try expect_count(.zig, zig_braced, 1);
    try expect_count(.zig, zig_braceless, 1);
    try testing.expect_quiet(@This(), .zig, zig_guards);
}

test "other languages report hanging else-if chains" {
    const rust = "fn f(k: u32) {\n    let mut t = 0;\n    if k == 1 {\n        t = 1;\n" ++
        "    } else if k == 2 {\n        t = 2;\n    }\n    use_val(t);\n}\n";

    const go = "package p\n\nfunc f(k int) int {\n\tt := 0\n\tif k == 1 {\n\t\tt = 1\n" ++
        "\t} else if k == 2 {\n\t\tt = 2\n\t}\n\treturn t\n}\n";

    const javascript = "function f(k) {\n    let t = 0;\n    if (k === 1) {\n        t = 1;\n" ++
        "    } else if (k === 2) {\n        t = 2;\n    }\n    return t;\n}\n";

    const odin = "package p\n\nf :: proc(k: int) -> int {\n    t := 0\n    if k == 1 {\n" ++
        "        t = 1\n    } else if k == 2 {\n        t = 2\n    }\n    return t\n}\n";

    try expect_count(.rust, rust, 1);
    try expect_count(.go, go, 1);
    try expect_count(.javascript, javascript, 1);
    try expect_count(.typescript, javascript, 1);
    try expect_count(.odin, odin, 1);
}

test "a javascript unbraced then-body if is not counted as an else-if arm" {
    const nested = "function f(a, b, c, d) {\n    if (a) if (b) if (c) if (d) x();\n}\n";

    const dangling = "function f(a, b, c) {\n" ++
        "    if (a) x(); else if (b) if (c) y(); else z();\n}\n";

    const closed = "function f(a, b) {\n    if (a) x(); else if (b) y(); else z();\n}\n";

    try testing.expect_quiet(@This(), .javascript, nested);
    try testing.expect_quiet(@This(), .typescript, nested);
    try testing.expect_anchors(@This(), .javascript, dangling, &.{.{ 2, 22 }});
    try testing.expect_anchors(@This(), .typescript, dangling, &.{.{ 2, 22 }});
    try testing.expect_quiet(@This(), .javascript, closed);
}
