const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const stream = scylla.stream;
const assert_density = @import("../shape.zig").assert_density;
const control = @import("../control.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const trivial_assert = @import("trivial_assert.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const TokenRange = Context.TokenRange;
const View = scylla.View;

const Checker = struct {
    aliases: assert_density.ZigAliases,
    memo: trivial_assert.Memo,

    fn init(context: *const Context) Checker {
        assert(context.source.len <= std.math.maxInt(u32));

        var checker: Checker = .{
            .aliases = undefined,
            .memo = .empty,
        };

        checker.aliases.collect(context);

        assert(checker.memo.implemented == null);

        return checker;
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use single-line `if` to assert an implication: `if (a) assert(b)`.\"",
        },
    },
    .code = "TS047",
    .default_on = false,
    .description = "An implication is written as a single-line branch, so the condition and the " ++
        "assertion it guards read as one statement.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "assert-implication",
    .severity = .information,
    .summary = "Write an implication as a single-line `if`",
    .url = "",
};

pub fn run(context: *const Context, sink: *Sink) void {
    var checker: Checker = .init(context);
    var branches = context.views(.branch);

    for (0..branches.remaining) |_| {
        const branch = branches.next() orelse break;
        if (branch.is_an_arm()) continue;

        const header = Frame.header_of(context, branch);

        assert(header <= context.tokens.len);

        if (header >= context.tokens.len) continue;
        if (is_plain_else(context, header)) continue;
        if (binds_a_pattern(context, header)) continue;

        const folds = if (Frame.of(context, branch)) |frame|
            implication_folds(context, &checker, frame)
        else
            braceless_implication_folds(context, &checker, branch, header);

        if (!folds) continue;

        assert(header < context.tokens.len);

        const message = if (context.conventions.formatter_splits_one_line_branches)
            "the branch guards one assertion; move any comment above the branch or drop blank lines"
        else
            "the branch guards one assertion; state the implication on a single line";

        sink.report(context.tokens[header].span(), message);
    }
}

fn is_plain_else(context: *const Context, header: u32) bool {
    assert(header < context.tokens.len);

    const token = context.tokens[header];
    if (!token.is_keyword(.branch_else)) return false;
    return !std.mem.eql(u8, context.text(token), "elif");
}

fn implication_folds(context: *const Context, checker: *Checker, frame: Frame) bool {
    assert(frame.header < context.tokens.len);
    assert(frame.start < context.tokens.len);

    if (carries_an_alternative(context, frame)) return false;
    if (condition_wraps(context, .{ .end = frame.start, .start = frame.header })) return false;

    const lines = context.lines_of(frame.span(context.tokens));
    if (lines <= lines_the_formatter_needs(context, frame)) return false;

    const assertion = assertion_alone(context, checker, frame) orelse return false;

    return folds_within_the_line_limit(context, frame.start, assertion);
}

fn braceless_implication_folds(
    context: *const Context,
    checker: *Checker,
    branch: View,
    header: u32,
) bool {
    assert(branch.span().end() <= context.source.len);
    assert(header < context.tokens.len);

    const span = branch.span();
    const after = context.lexer_index_from(span.end());

    assert(after <= context.tokens.len);

    if (control.significant_after(context, after)) |next| {
        if (context.tokens[next].is_keyword(.branch_else)) return false;
    }

    if (context.lines_of(span) < 2) return false;

    const children = branch.children();
    const body = children.last() orelse return false;
    const body_line = context.line_of(body.span().offset);
    if (body_line <= context.line_of(context.tokens[header].offset)) return false;
    if (context.lines_of(body.span()) != 1) return false;

    const opened = context.lexer_index_from(body.span().offset);
    if (follows_an_else(context, opened)) return false;
    if (condition_wraps(context, .{ .end = opened, .start = header })) return false;
    if (!asserts_alone(context, checker, body)) return false;
    return folds_within_the_line_limit(context, opened, body);
}

fn folds_within_the_line_limit(context: *const Context, opened: u32, assertion: View) bool {
    assert(opened <= context.tokens.len);
    assert(assertion.span().end() <= context.source.len);

    if (context.conventions.formatter_splits_one_line_branches) return true;

    const last = stream.significant_previous(context.tokens, opened) orelse return true;
    const head_line = context.line_span(context.line_of(context.tokens[last].offset));
    const head = context.source[head_line.offset..context.tokens[last].end()];
    if (std.mem.findScalar(u8, head, '\n') != null) return false;

    const start = assertion.span().offset;
    const tail_line = context.line_span(context.line_of(start));
    const tail = scan.trim_ascii(context.source[start..tail_line.end()]);
    var columns: u32 = 0;

    for (head) |byte| columns = support.column_after(columns, byte);

    columns = support.column_after(columns, ' ');

    for (context.grammar.branch_body_word) |byte| columns = support.column_after(columns, byte);

    if (context.grammar.branch_body_word.len > 0) columns = support.column_after(columns, ' ');

    for (tail) |byte| columns = support.column_after(columns, byte);

    return columns <= context.settings.thresholds.line_length_max;
}

fn follows_an_else(context: *const Context, opened: u32) bool {
    assert(opened <= context.tokens.len);

    const before = stream.significant_previous(context.tokens, opened) orelse return false;

    assert(before < opened);

    return context.tokens[before].is_keyword(.branch_else);
}

fn condition_wraps(context: *const Context, condition: TokenRange) bool {
    assert(condition.start < context.tokens.len);
    assert(condition.end <= context.tokens.len);

    if (condition.end <= condition.start) return false;

    const tokens = context.tokens;
    const last = stream.significant_previous(tokens, condition.end) orelse return false;

    assert(last >= condition.start);

    const header_line = context.line_of(tokens[condition.start].offset);

    return context.line_of(tokens[last].offset) > header_line;
}

fn binds_a_pattern(context: *const Context, header: u32) bool {
    assert(header < context.tokens.len);

    if (header + 1 >= context.tokens.len) return false;

    assert(header + 1 < context.tokens.len);

    return context.tokens[header + 1].is_keyword(.declare);
}

fn lines_the_formatter_needs(context: *const Context, frame: Frame) u32 {
    assert(frame.start < context.tokens.len);

    if (!context.conventions.formatter_splits_one_line_branches) return 1;

    const opened = context.tokens[frame.start];
    const braced = opened.kind == .block_start and opened.length > 0;
    const lines: u32 = if (braced) 3 else 2;

    assert(lines >= 2);
    assert(lines <= 3);

    return lines;
}

fn carries_an_alternative(context: *const Context, frame: Frame) bool {
    assert(frame.start < context.tokens.len);

    const end = frame.end orelse return false;

    assert(end < context.tokens.len);

    const next = control.significant_after(context, end + 1) orelse return false;

    assert(next > end);

    return context.tokens[next].is_keyword(.branch_else);
}

fn assertion_alone(context: *const Context, checker: *Checker, frame: Frame) ?View {
    assert(frame.header < context.tokens.len);

    var header = frame.header;

    if (context.tokens[header].is_keyword(.branch_else)) {
        if (header + 1 < context.tokens.len) {
            if (context.tokens[header + 1].is_keyword(.branch)) header += 1;
        }
    }

    assert(header < context.tokens.len);

    const opened = context.tokens[header].offset;
    const branch = context.view_at(.branch, opened) orelse return null;
    const statement = branch.as_statement() orelse return null;
    const body = statement.body() orelse return null;

    assert(body.index() >= branch.index());

    var statements = body.children();

    const only = statements.next() orelse {
        if (context.lines_of(body.span()) != 1) return null;
        if (!asserts_alone(context, checker, body)) return null;
        return body;
    };

    if (statements.next() != null) return null;
    if (context.lines_of(only.span()) != 1) return null;
    if (!asserts_alone(context, checker, only)) return null;
    return only;
}

fn asserts_alone(context: *const Context, checker: *Checker, statement: View) bool {
    assert(statement.parent() != null);
    assert(statement.span().end() <= context.source.len);

    return switch (statement.category()) {
        .branch, .loop, .match => false,
        else => if (context.front.language == .zig)
            assert_density.zig_statement_is_assertion(
                context,
                &checker.aliases,
                statement,
                &checker.memo,
            )
        else if (is_awaited_javascript_assertion(context, statement))
            true
        else
            context.is_assertion(statement),
    };
}

fn is_awaited_javascript_assertion(context: *const Context, statement: View) bool {
    assert(statement.parent() != null);
    assert(statement.span().end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    const inner = unwrapped_expression_statement(statement);
    if (inner != .javascript) return false;
    if (inner.javascript.kind() != .await_expression) return false;

    const first = context.significant_from(inner.span().offset) orelse return false;
    if (!std.mem.eql(u8, context.text(context.tokens[first]), "await")) return false;

    const next = context.significant_after(first) orelse return false;

    assert(next > first);

    return context.tokens[next].is_keyword(.assert);
}

fn unwrapped_expression_statement(statement: View) View {
    assert(statement.index() < statement.node_count());

    if (statement != .javascript) return statement;
    if (statement.javascript.kind() != .expression_statement) return statement;

    var children = statement.children();
    const only = children.next() orelse return statement;
    if (children.next() != null) return statement;

    assert(only.index() > statement.index());

    return only;
}

test "a three line rust branch is the form rustfmt leaves" {
    const source = "fn f() {\n    if ready {\n        assert!(value);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a padded rust branch is reported" {
    const source = "fn f() {\n    if ready {\n        // why\n        assert!(value);\n    }\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a rust if let is not an implication" {
    const source = "fn f() {\n    if let Some(x) = held {\n        // why\n        assert!(x);\n" ++
        "}\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a multiline zig assert branch is reported" {
    const source = "fn f() void {\n    if (ready) {\n        assert(value);\n    }\n}\n";
    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a braceless two line implication is reported" {
    const source = "function f(a, b) {\n    if (a)\n        assert(b);\n}\n";
    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a nested implication is control flow rather than one assertion" {
    const source = "fn f(held: ?u32, ready: bool) void {\n    if (held) |index| {\n" ++
        "        if (ready) assert(index > 0);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a loop around an assertion is control flow rather than one assertion" {
    const source = "fn f(ready: bool, items: []const u32, count: u32) void {\n" ++
        "    if (ready) {\n        for (items) |item| assert(item > 0);\n    }\n\n" ++
        "    if (ready) {\n        while (count > 0) assert(count > 1);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an else if branch anchors at the if" {
    const source = "fn f(a: u32, b: u32) void {\n    if (a > 0) {\n        assert(a > 0);\n" ++
        "} else if (b > 0) {\n        assert(b > 0);\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 4, 8 }});
}

test "a branch whose condition wraps cannot fold onto one line" {
    const source = "fn f(key_size: u32, value_size: u32, padding: u32) void {\n" ++
        "    if ((key_size == 8 and value_size == 128) or\n" ++
        "        (key_size == 16 and value_size == 16))\n" ++
        "    {\n        assert(padding == 0);\n    }\n}\n";

    const braceless = "function f(a, b, c) {\n    if (a &&\n        b)\n        assert(c);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
    try testing.expect_quiet(@This(), .javascript, braceless);
}

test "an implication too wide to fold keeps its braces" {
    const source = "fn f(header: Header, self: *Replica) void {\n" ++
        "    if (header.op <= self.op_prepare_max()) {\n" ++
        "        assert(header.checkpoint_id == self.checkpoint_id_for_op(header.op).?);\n" ++
        "    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an implication folds only where the folded line fits the column limit" {
    const gpa = std.testing.allocator;
    const fits: [71]u8 = @splat('b');
    const wide: [72]u8 = @splat('b');

    const source = try gpa.print(
        "fn f(a: bool, value: u32) void {{\n    if (a) {{\n" ++
            "        assert(value == {s});\n    }}\n\n    if (a) {{\n        assert(value == " ++
            "{s});\n    }}\n}}\n",
        .{ &fits, &wide },
    );

    defer gpa.free(source);

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 5 }});
}

test "an odin implication folds with its do word inside the column limit" {
    const source = "package probe\n\nlocked :: proc(a: ^Allocator) {\n" ++
        "\twhen intrinsics.has_target_feature(\"atomics\") {\n" ++
        "\t\tassert(intrinsics.atomic_load(&a.mu) != .Unlocked)\n\t}\n\n" ++
        "\twhen ODIN_DEBUG {\n\t\tassert(a != nil)\n\t}\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 8, 2 }});
}

test "an odin panic is the assertion idiom rather than an implication" {
    const source = "package probe\n\ncheck :: proc(ok: bool, count: int) {\n" ++
        "\tif !ok || count > 0 {\n\t\tpanic(\"parser error\")\n\t}\n\n" ++
        "\tif !ok || count > 0 {\n\t\tassert(count == 0)\n\t}\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 8, 2 }});
}

test "an if expression whose last arm is an else is a case split" {
    const source = "fn f(comptime name: []const u8) type {\n    return if (comptime " ++
        "eql(name, \"Account\"))\n        AccountFlags\n    else if (comptime eql(name, " ++
        "\"QueryFilter\"))\n        QueryFilterFlags\n    else\n        unreachable;\n}\n\n" ++
        "fn g(ready: bool) u32 {\n    return if (ready)\n        remove(key)\n    else\n" ++
        "        unreachable;\n}\n\nfn h(ready: bool) u32 {\n    return if (ready) " ++
        "remove(key) else\n        unreachable;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig else error capture block is not an implication" {
    const source = "fn f(held: anyerror!u32) void {\n" ++
        "    if (held) |_| unreachable else |err| {\n" ++
        "        assert(@intFromError(err) != 0);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig multiline comptime unreachable branch is reported" {
    const multiline = "fn f(comptime T: type) void {\n    if (@sizeOf(T) != 8) {\n" ++
        "        comptime unreachable;\n    }\n}\n";

    const single = "fn f(comptime T: type) void {\n" ++
        "    if (@sizeOf(T) != 8) comptime unreachable;\n}\n";

    try testing.expect_anchors(@This(), .zig, multiline, &.{.{ 2, 5 }});
    try testing.expect_quiet(@This(), .zig, single);
}

test "a python padded trailing elif is reported" {
    const trailing = "def f(a, b, c):\n    if a:\n        work()\n    elif b:\n" ++
        "        # why\n        assert c\n";

    const followed = "def f(a, b, c):\n    if a:\n        work()\n    elif b:\n" ++
        "        # why\n        assert c\n    else:\n        other()\n";

    const compact = "def f(a, b, c):\n    if a:\n        work()\n    elif b:\n" ++
        "        assert c\n";

    try testing.expect_anchors(@This(), .python, trailing, &.{.{ 4, 5 }});
    try testing.expect_quiet(@This(), .python, followed);
    try testing.expect_quiet(@This(), .python, compact);
}

test "a zig branch follows TS004 on receivers, trivial checks, and chained aliases" {
    const quiet = "const std = @import(\"std\");\nconst expect = std.testing.expect;\n\n" ++
        "const Parser = struct {\n    fn expect(p: *Parser, ok: bool) void {\n" ++
        "        _ = p;\n        _ = ok;\n    }\n\n" ++
        "    fn assert(p: *Parser, ok: bool) void {\n" ++
        "        _ = p;\n        _ = ok;\n    }\n};\n\n" ++
        "fn check(p: *Parser, a: bool) !void {\n" ++
        "    if (a) {\n        p.expect(a);\n    }\n" ++
        "    if (a) {\n        p.assert(a);\n    }\n" ++
        "    if (a) {\n        try expect(true);\n    }\n}\n";

    const chained = "const std = @import(\"std\");\nconst t = std.testing;\n" ++
        "const expect = t.expect;\n\nfn check(a: bool, b: bool) !void {\n" ++
        "    if (a) {\n        try expect(b);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, chained, &.{.{ 6, 5 }});
}

test "a javascript parser call or prefix helper is not an assertion implication" {
    const quiet = "function f(a, headers, log) {\n" ++
        "    if (a) {\n        this.expect(')');\n    }\n" ++
        "    if (a) {\n        this.expectJSX('/');\n    }\n" ++
        "    if (a) {\n        this._style.expectIncomingStyle();\n    }\n" ++
        "    if (a) {\n        assertValidHeaders(headers);\n    }\n" ++
        "    if (a) {\n        expectElapsed(log[0].stack, 1);\n    }\n}\n";

    const reported = "function f(a, b, c) {\n" ++
        "    if (a) {\n        assert.ok(b);\n    }\n" ++
        "    if (a) {\n        invariant(b, 'msg');\n    }\n" ++
        "    if (a) {\n        expect(b).toBe(c);\n    }\n}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 5 },
        .{ 5, 5 },
        .{ 8, 5 },
    });
}

test "an awaited javascript assertion implication is reported" {
    const reported = "async function f(a, b, c, run) {\n" ++
        "    if (a) {\n        await expect(b).resolves.toBe(c);\n    }\n" ++
        "    if (a) {\n        await assert.rejects(run);\n    }\n" ++
        "    if (a)\n        await expect(b).toBe(c);\n}\n";

    const quiet = "async function f(a, b, c) {\n" ++
        "    if (a) {\n        await this.expect(')');\n    }\n" ++
        "    if (a) {\n        await expect(b) + 1;\n    }\n" ++
        "    if (a) await expect(b).resolves.toBe(c);\n}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 5 },
        .{ 5, 5 },
        .{ 8, 5 },
    });
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 2, 5 },
        .{ 5, 5 },
        .{ 8, 5 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "a language whose formatter splits one-line branches asks to remove padding" {
    const split_message = "the branch guards one assertion; move any comment above the branch " ++
        "or drop blank lines";

    const single_line_message = "the branch guards one assertion; state the implication on a " ++
        "single line";

    const go_source = "package main\n\nfunc f(a bool, b bool) {\n\tif a {\n\t\t// why\n" ++
        "\t\tassert(b)\n\t}\n}\n";

    const rust_source = "fn f(a: bool, b: bool) {\n    if a {\n\n        assert!(b);\n    }\n}\n";
    const python_source = "def f(a, b):\n    if a:\n        # why\n        assert b\n";
    const zig_source = "fn f(a: bool, b: bool) void {\n    if (a) {\n" ++
        "        assert(b);\n    }\n}\n";

    try testing.expect_findings(@This(), .go, go_source, &.{split_message});
    try testing.expect_findings(@This(), .rust, rust_source, &.{split_message});
    try testing.expect_findings(@This(), .python, python_source, &.{split_message});
    try testing.expect_findings(@This(), .zig, zig_source, &.{single_line_message});
}
