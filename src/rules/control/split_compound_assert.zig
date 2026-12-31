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

const Claim = struct {
    matched: bool = false,
    negated: bool,
};

const MatcherKind = enum {
    falsehood,
    none,
    truth,
    value,
};

const Peeled = struct {
    negated: bool,
    range: TokenRange,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Split compound assertions: prefer `assert(a); assert(b);` over " ++
                "`assert(a and b);`. The former is simpler to read, and provides more precise " ++
                "information if the condition fails.\"",
        },
    },
    .code = "TS024",
    .default_on = true,
    .description = "A compound assertion splits into one assertion per condition, so a failure " ++
        "reports which half broke.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "split-compound-assert",
    .severity = .warning,
    .summary = "Prefer `assert(a); assert(b);` over `assert(a and b);`",
    .url = "",
};

const alias_depth_max: u32 = 8;
const arrow_marker = "=>";
const condition_depth_max: u32 = 32;
const falsehood_matchers = [_][]const u8{ "toBeFalse", "toBeFalsy" };
const js_equality_helpers = [_][]const u8{ "equal", "strictEqual" };
const matcher_chain_max: u32 = 4;
const negation_property = "not";
const operand_openers = [_][]const u8{ "!=", ",", "<", "<=", "=", "==", ">=", "||" };
const receiver_words = [_][]const u8{ "self", "super", "this" };
const settled_properties = [_][]const u8{ "rejects", "resolves" };
const ternary_marker = "?";
const truth_matchers = [_][]const u8{ "toBeTrue", "toBeTruthy" };

pub fn run(context: *const Context, sink: *Sink) void {
    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        if (!support.asserts_at(context, index)) continue;
        if (support.matches_through_a_receiver(context, index)) continue;

        const helper = support.assertion_helper_name(context, index);
        const condition = support.assert_condition(context, index) orelse continue;
        const claim = condition_claim(context, index, helper, condition) orelse continue;
        if (!splits_into_conjuncts(context, condition, claim)) continue;

        const head = anchor_of(context, index);

        assert(head <= index);

        sink.report(
            context.tokens[head].span(),
            "the assertion is compound; write one assertion for each condition",
        );
    }
}

fn condition_claim(
    context: *const Context,
    index: u32,
    helper: []const u8,
    condition: TokenRange,
) ?Claim {
    assert(helper.len > 0);
    assert(index < context.tokens.len);
    assert(condition.start <= condition.end);

    if (support.is_condition_helper(helper)) {
        return switch (matcher_kind(context, index)) {
            .falsehood => .{ .matched = true, .negated = true },
            .none => .{ .negated = support.is_falsehood_helper(helper) },
            .truth => .{ .matched = true, .negated = false },
            .value => null,
        };
    }

    const negated = js_equality_polarity(context, index, helper, condition) orelse return null;

    return .{ .negated = negated };
}

fn js_equality_polarity(
    context: *const Context,
    index: u32,
    helper: []const u8,
    condition: TokenRange,
) ?bool {
    assert(index < context.tokens.len);
    assert(condition.end <= context.tokens.len);

    if (context.front.language != .javascript) {
        if (context.front.language != .typescript) return null;
    }

    if (!scan.word_in(&js_equality_helpers, helper)) return null;

    const arguments = support.assert_arguments(context, index) orelse return null;
    const last = arguments.end - 1;
    if (condition.end >= last) return null;

    const group: scylla.Brackets.Range = .{ .first = arguments.start, .last = last };
    const second_start = stream.significant_next(
        context.tokens,
        .{ .from = condition.end + 1, .until = last },
    ) orelse return null;

    const second_end = context.pairs.argument_end(second_start, group);
    const trimmed_end = significant_end(
        context.tokens,
        .{ .end = second_end, .start = second_start },
    );

    if (second_start + 1 != trimmed_end) return null;

    const expected = context.text(context.tokens[second_start]);
    if (std.mem.eql(u8, expected, "true")) return false;
    if (std.mem.eql(u8, expected, "false")) return true;
    return null;
}

fn anchor_of(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..alias_depth_max) |_| {
        const separator = context.significant_before(cursor) orelse break;
        const separator_token = context.tokens[separator];
        const is_separator = separator_token.is_punctuation(.dot) or
            (separator_token.is_punctuation(.colon) and context.is_path_separator(separator_token));

        if (!is_separator) break;

        const before = context.significant_before(separator) orelse break;
        const token = context.tokens[before];

        if (token.is_punctuation(.paren_close)) {
            const open = context.pairs.partner_of(before) orelse break;
            const callee = context.significant_before(open) orelse break;

            const unnamed = context.tokens[callee].kind != .identifier and
                !context.tokens[callee].is_keyword(.import);

            if (unnamed) {
                break;
            }

            cursor = callee;

            continue;
        }

        const receiver = token.kind == .identifier or
            token.is_keyword(.assert) or
            (token.is_keyword(.other) and scan.word_in(&receiver_words, context.text(token)));

        if (!receiver) break;

        cursor = before;
    }

    assert(cursor <= index);

    return cursor;
}

fn splits_into_conjuncts(context: *const Context, condition: TokenRange, claim: Claim) bool {
    assert(condition.start <= condition.end);

    const stripped = peeled(context, condition, claim.negated);
    const inner = stripped.range;
    const effective = stripped.negated;
    const refuted = claim.matched and effective and claim.negated;

    assert(inner.start <= inner.end);
    assert(inner.end <= context.tokens.len);

    var splittable = false;
    var depth: u32 = 0;

    for (context.tokens[inner.start..inner.end], inner.start..) |candidate, index| {
        if (control.opens_a_nesting(context, candidate)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, candidate)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (candidate.is_keyword(.branch)) return false;
        if (candidate.is_keyword(.loop)) return false;
        if (opens_an_arrow(context, candidate)) return false;
        if (opens_a_ternary(context, candidate)) return false;

        if (candidate.is_punctuation(.bar_double)) {
            if (!effective) return false;

            splittable = true;

            continue;
        }

        if (!candidate.is_punctuation(.ampersand_double)) continue;
        if (opens_an_operand(context, @intCast(index))) continue;

        const claimed = !effective or refuted;
        if (claimed) splittable = true;
    }

    return splittable;
}

fn matcher_kind(context: *const Context, index: u32) MatcherKind {
    assert(index < context.tokens.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        .css, .go, .markup, .odin, .python, .rust, .zig => return .none,
    }

    const arguments = support.assert_arguments(context, index) orelse return .none;
    const tokens = context.tokens;
    var cursor = arguments.end;
    var flipped = false;
    if (cursor >= tokens.len) return .none;
    if (!tokens[cursor].is_punctuation(.dot)) return .none;

    for (0..matcher_chain_max) |_| {
        if (cursor + 2 >= tokens.len) return .value;
        if (!tokens[cursor].is_punctuation(.dot)) return .value;

        const member = tokens[cursor + 1];
        if (member.kind != .identifier) return .value;

        const name = context.text(member);

        if (tokens[cursor + 2].is_punctuation(.paren_open)) {
            const kind = matcher_call_kind(context, &.{
                .name = name,
                .open = cursor + 2,
            });

            return if (flipped) matcher_kind_flipped(kind) else kind;
        }

        if (std.mem.eql(u8, name, negation_property)) {
            cursor += 2;
            flipped = !flipped;

            continue;
        }

        if (scan.word_in(&settled_properties, name)) return .value;
        return .value;
    }

    return .value;
}

fn matcher_kind_flipped(kind: MatcherKind) MatcherKind {
    assert(kind != .none);

    const flipped: MatcherKind = switch (kind) {
        .falsehood => .truth,
        .none => .none,
        .truth => .falsehood,
        .value => .value,
    };

    assert((flipped == .value) == (kind == .value));

    return flipped;
}

fn matcher_call_kind(
    context: *const Context,
    options: *const struct { name: []const u8, open: u32 },
) MatcherKind {
    assert(options.open < context.tokens.len);
    assert(context.tokens[options.open].is_punctuation(.paren_open));

    if (scan.word_in(&truth_matchers, options.name)) return .truth;
    if (scan.word_in(&falsehood_matchers, options.name)) return .falsehood;

    const close = context.pairs.partner_of(options.open) orelse return .value;
    const first = stream.significant_next(
        context.tokens,
        .{ .from = options.open + 1, .until = close },
    ) orelse return .value;

    const group: scylla.Brackets.Range = .{ .first = options.open + 1, .last = close };
    var start = first;
    var end = context.pairs.argument_end(first, group);

    for (0..condition_depth_max) |_| {
        start = stream.significant_next(
            context.tokens,
            .{ .from = start, .until = end },
        ) orelse return .value;

        end = significant_end(context.tokens, .{ .end = end, .start = start });

        if (start + 2 > end) break;
        if (!context.tokens[start].is_punctuation(.paren_open)) break;

        const inner = grouping_inside(context, .{ .end = end, .start = start }) orelse break;

        start = inner.start;
        end = inner.end;
    }

    if (start + 1 != end) return .value;

    const expected = context.text(context.tokens[start]);
    if (std.mem.eql(u8, expected, "true")) return .truth;
    if (std.mem.eql(u8, expected, "false")) return .falsehood;
    return .value;
}

fn opens_an_arrow(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (!context.conventions.arrows_open_lambdas) return false;
    if (!token.is_punctuation(.other)) return false;
    return std.mem.eql(u8, context.text(token), arrow_marker);
}

fn opens_an_operand(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const first = pair_start(context, index);
    const before = context.significant_before(first) orelse return true;
    const previous = context.tokens[before];

    assert(before < first);

    if (previous.kind != .punctuation) return false;
    if (previous.is_punctuation(.ampersand_double)) return true;
    return scan.word_in(&operand_openers, context.text(previous));
}

fn pair_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_punctuation(.ampersand_double));

    if (index == 0) return index;

    const previous = context.tokens[index - 1];
    if (!previous.is_punctuation(.ampersand_double)) return index;
    if (previous.end() != context.tokens[index].offset) return index;
    return index - 1;
}

fn opens_a_ternary(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    switch (context.front.language) {
        .javascript, .typescript => {},
        .css, .go, .markup, .odin, .python, .rust, .zig => return false,
    }

    return std.mem.eql(u8, context.text(token), ternary_marker);
}

fn peeled(context: *const Context, condition: TokenRange, negated: bool) Peeled {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    var start = condition.start;
    var end = condition.end;
    var flipped = negated;

    for (0..condition_depth_max) |_| {
        start = stream.significant_next(context.tokens, .{ .from = start, .until = end }) orelse {
            start = end;

            break;
        };

        end = significant_end(context.tokens, .{ .end = end, .start = start });

        if (start + 2 > end) break;

        if (support.peel_assertion_wrapper(context, .{ .end = end, .start = start })) |inner| {
            start = inner.start;
            end = inner.end;

            continue;
        }

        if (context.tokens[start].is_punctuation(.paren_open)) {
            if (grouping_inside(context, .{ .end = end, .start = start })) |inner| {
                start = inner.start;
                end = inner.end;

                continue;
            }
        }

        const unwrapped = negated_group(context, .{ .end = end, .start = start }) orelse break;
        if (unwrapped.negated) flipped = !flipped;

        start = unwrapped.range.start;
        end = unwrapped.range.end;
    }

    assert(start >= condition.start);
    assert(start <= end);

    return .{ .negated = flipped, .range = .{ .end = end, .start = start } };
}

fn grouping_inside(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start + 2 <= range.end);
    assert(context.tokens[range.start].is_punctuation(.paren_open));

    const partner = context.pairs.partner_of(range.start) orelse return null;
    if (partner != range.end - 1) return null;

    const inside: TokenRange = .{ .end = partner, .start = range.start + 1 };
    if (control.top_level_punctuation(context, inside, .comma) != null) return null;
    return inside;
}

fn negated_group(context: *const Context, range: TokenRange) ?Peeled {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;
    var flipped = false;
    var saw_bang = false;

    for (0..condition_depth_max) |_| {
        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor, .until = range.end },
        ) orelse return null;

        if (!context.tokens[cursor].is_punctuation(.bang)) break;

        saw_bang = true;
        flipped = !flipped;
        cursor += 1;
    }

    if (!saw_bang) return null;
    if (cursor + 2 > range.end) return null;

    const inner = if (context.tokens[cursor].is_punctuation(.paren_open))
        grouping_inside(context, .{ .end = range.end, .start = cursor })
    else
        support.peel_assertion_wrapper(context, .{ .end = range.end, .start = cursor });

    const inside = inner orelse return null;

    return .{ .negated = flipped, .range = inside };
}

fn significant_end(tokens: []const Token, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var end = range.end;

    for (0..range.end - range.start) |_| {
        if (Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    assert(end >= range.start);
    assert(end <= range.end);

    return end;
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

test "a closure body conjunction does not split the assert" {
    const source = "fn f() {\n    assert!(items.iter().all(|item| {\n" ++
        "item.a > 0 && item.b > 0\n    }));\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a negated conjunction does not split the assert" {
    const source = "fn f() void {\n    assert(!(a == 1 and b == 2));\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a nested disjunction does not veto the split" {
    try expect_count(.zig, "fn f() void {\n    assert(a and (b or c));\n}\n", 1);
}

test "a top level disjunction vetoes the split" {
    try testing.expect_quiet(@This(), .zig, "fn f() void {\n    assert((a and b) or c);\n}\n");
}

test "a python leading group is not the whole condition" {
    try testing.expect_quiet(@This(), .python, "def f(a, b, c):\n    assert (a and b) or c\n");
}

test "a python conjunction of groups splits" {
    try expect_count(.python, "def f(a, b):\n    assert (a) and (b)\n", 1);
}

test "a go testify condition splits" {
    const source = "package main\n\nfunc f(t *testing.T) {\n\trequire.True(t, a && b)\n" ++
        "\tassert.True(t, a && b)\n}\n";

    try expect_count(.go, source, 2);
}

test "a node assert condition splits" {
    try expect_count(.javascript, "function f(a, b) {\n    assert.ok(a && b);\n}\n", 1);
}

test "a conjunction whose value a matcher compares is a guarded read" {
    const guarded = "test(\"a\", () => {\n" ++
        "    expect(!held.ok && held.error.count).toEqual(1);\n" ++
        "    expect(held !== undefined && held.text).not.toMatch(\"a\");\n});\n";

    const judged = "test(\"a\", () => {\n    expect(1 in out && 3 in out).toEqual(true);\n" ++
        "    expect(a && b).not.toBe(false);\n    expect(a && b).toBeTruthy();\n});\n";

    try testing.expect_quiet(@This(), .typescript, guarded);
    try expect_count(.typescript, judged, 3);
}

test "a double reference in a type joins no conjuncts" {
    const source = "const _: () = assert!(size_of::<Arc<Box<str>>>() == size_of::<&&str>());\n";
    const compared = "fn f(a: &&u8, b: u8) {\n    assert!(a == &&b);\n}\n";
    const joined = "fn f(a: bool) {\n    assert!(size_of::<&&str>() == 8 && a);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try testing.expect_quiet(@This(), .rust, compared);
    try expect_count(.rust, joined, 1);
}

test "a negated conjunct still splits the assert" {
    const source = "fn f() void {\n    assert(!a and b);\n    assert(a and !b);\n}\n";

    try expect_count(.zig, source, 2);
}

test "a python not is not a macro bang" {
    try expect_count(.python, "def f(a, b):\n    assert a and not b\n", 1);
}

test "a parenthesis free python assert splits" {
    try expect_count(.python, "def f(value):\n    assert value.args and value.text\n", 1);
}

test "a compound assert is reported" {
    try expect_count(.rust, "fn f() {\n    assert!(a && b);\n}\n", 1);
}

test "an aliased zig expectation splits" {
    const source = "const std = @import(\"std\");\nconst expect = std.testing.expect;\n\n" ++
        "test \"a\" {\n    try expect(a and b);\n    try expect(a);\n}\n";

    try expect_count(.zig, source, 1);
}

test "a zig assertion called through a renamed alias splits" {
    const renamed = "const std = @import(\"std\");\nconst check = std.debug.assert;\n\n" ++
        "fn both(a: bool, b: bool) void {\n    check(a and b);\n}\n";

    const unrelated = "const check = validate;\n\nfn validate(condition: bool) void {\n" ++
        "    _ = condition;\n}\n\nfn both(a: bool, b: bool) void {\n    check(a and b);\n}\n";

    try expect_count(.zig, renamed, 1);
    try testing.expect_quiet(@This(), .zig, unrelated);
}

test "a conjunction inside a conditional expression does not split the assert" {
    const python = "def f(a, b, c):\n    assert a if b and c else c\n" ++
        "    assert (a and b) if c else a\n";

    const javascript = "function f(a, b, c) {\n    assert.ok(c ? a && b : a);\n}\n";
    const zig = "fn f() void {\n    assert(if (c) a and b else a);\n}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .zig, zig);
}

test "a conditional expression nested in a conjunct still splits" {
    const python = "def f(a, b, c, d):\n    assert a and (b if c else d)\n";
    const javascript = "function f(a, b) {\n    assert.ok(a?.b && b);\n}\n";

    try expect_count(.python, python, 1);
    try expect_count(.javascript, javascript, 1);
}

test "a conjunction inside a format string field belongs to the field" {
    const source = "def f(a, b):\n    assert f\"{a and b}\"\n    assert f\"{a}\" and b\n";

    try expect_count(.python, source, 1);
}

test "a python chained comparison is a single relational claim" {
    const source = "def f(index, limit):\n    assert 0 <= index < limit\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a negated helper splits on or and ignores and" {
    const python = "def f(self, opened, closed, third):\n" ++
        "    self.assertFalse(opened and closed)\n" ++
        "    self.assertFalse(opened or closed)\n" ++
        "    self.assertFalse((opened or closed) and third)\n" ++
        "    self.assertFalse(opened or (closed and third))\n";

    const go = "package main\n\nfunc f(t *testing.T, a bool, b bool) {\n" ++
        "\trequire.False(t, a && b)\n\trequire.False(t, a || b)\n}\n";

    try expect_count(.python, python, 2);
    try expect_count(.go, go, 1);
}

test "a value comparison or mock helper is not a condition helper" {
    const python = "def f(self, user, mock):\n" ++
        "    self.assertEqual(user and user.name, \"Ann\")\n" ++
        "    mock.assert_called_with(user and user.id)\n";

    const zig = "const std = @import(\"std\");\n\ntest \"a\" {\n" ++
        "    try std.testing.expectEqual(a and b, c);\n}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .zig, zig);
}

test "a zig expectation called through a renamed std.testing alias splits" {
    const direct = "const std = @import(\"std\");\nconst t = std.testing;\n\n" ++
        "test \"a\" {\n    try t.expect(a and b);\n    try t.expect(a);\n}\n";

    const chained = "const zig_std = @import(\"std\");\nconst t = zig_std.testing;\n" ++
        "const u = t;\n\ntest \"a\" {\n    try u.expect(a and b);\n}\n";

    const imported = "const t = @import(\"std\").testing;\n\n" ++
        "test \"a\" {\n    try t.expect(a and b);\n}\n";

    const local = "const std = @import(\"std\");\n\ntest \"a\" {\n" ++
        "    const t = std.testing;\n    try t.expect(a and b);\n}\n";

    const member_alias = "const std = @import(\"std\");\nconst t = std.testing;\n" ++
        "const dbg = std.debug;\npub const expect = t.expect;\nconst check = t.expect;\n" ++
        "const verify = dbg.assert;\nconst same = t.expectEqual;\n\n" ++
        "test \"a\" {\n    try expect(a and b);\n    try check(a and b);\n" ++
        "    verify(a and b);\n    try same(a and b, c);\n}\n";

    const quiet = "const std = @import(\"std\");\nconst t = std.testing;\n\n" ++
        "fn parse(parser: *Parser) !void {\n    try parser.expect(a and b);\n" ++
        "    try parser.t.expect(a and b);\n}\n\n" ++
        "fn shadowed(t: *Parser) !void {\n    try t.expect(a and b);\n}\n";

    try expect_count(.zig, direct, 1);
    try expect_count(.zig, chained, 1);
    try expect_count(.zig, imported, 1);
    try expect_count(.zig, local, 1);
    try expect_count(.zig, member_alias, 3);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a negated disjunction splits and a negated conjunction stays quiet" {
    const python_splits = "def f(self, opened, closed, third):\n" ++
        "    assert not (opened or closed)\n" ++
        "    assert not (opened or closed or third)\n" ++
        "    assert not (opened or (closed and third))\n" ++
        "    assert not not (opened and closed)\n" ++
        "    assert not (not (opened and closed))\n" ++
        "    assert not (opened or closed) and third\n" ++
        "    self.assertFalse(not (opened and closed))\n";

    const python_quiet = "def f(self, opened, closed, third, items):\n" ++
        "    assert not (opened and closed)\n" ++
        "    assert not ((opened or closed) and third)\n" ++
        "    assert not not (opened or closed)\n" ++
        "    assert not opened or closed\n" ++
        "    assert not (opened and closed) or third\n" ++
        "    assert not (opened or closed, third)\n" ++
        "    assert not (x or y for x, y in items)\n" ++
        "    self.assertFalse(not (opened or closed))\n";

    const zig_splits = "fn f(opened: bool, closed: bool) void {\n" ++
        "    assert(!(opened or closed));\n" ++
        "    assert(!!(opened and closed));\n}\n";

    const zig_quiet = "fn f(opened: bool, closed: bool) void {\n" ++
        "    assert(!(opened and closed));\n" ++
        "    assert(!opened or closed);\n}\n";

    const rust_splits = "fn f(a: bool, b: bool) {\n    assert!(!(a || b));\n}\n";
    const rust_quiet = "fn f(a: bool, b: bool) {\n    assert!(!(a && b));\n}\n";
    const js_splits = "function f(a, b) {\n    assert.ok(!(a || b));\n}\n";
    const js_quiet = "function f(a, b) {\n    assert.ok(!(a && b));\n}\n";

    const go_splits = "package main\n\nfunc f(t *testing.T, a bool, b bool) {\n" ++
        "\trequire.True(t, !(a || b))\n}\n";

    const go_quiet = "package main\n\nfunc f(t *testing.T, a bool, b bool) {\n" ++
        "\trequire.True(t, !(a && b))\n}\n";

    const odin_splits = "package p\n\nf :: proc(a: bool, b: bool) {\n" ++
        "    ensure(!(a || b))\n}\n";

    const odin_quiet = "package p\n\nf :: proc(a: bool, b: bool) {\n" ++
        "    ensure(!(a && b))\n}\n";

    try expect_count(.python, python_splits, 7);
    try testing.expect_quiet(@This(), .python, python_quiet);
    try expect_count(.zig, zig_splits, 2);
    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try expect_count(.rust, rust_splits, 1);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try expect_count(.javascript, js_splits, 1);
    try testing.expect_quiet(@This(), .javascript, js_quiet);
    try expect_count(.go, go_splits, 1);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try expect_count(.odin, odin_splits, 1);
    try testing.expect_quiet(@This(), .odin, odin_quiet);
}

test "a python non-assertion helper named ok, ensure, expect, or debug_assert is quiet" {
    const quiet = "def f(self, a, b):\n    ok(a and b)\n    self.ok(a and b)\n" ++
        "    ensure(a and b)\n    expect(a and b)\n    debug_assert(a and b)\n";

    const splits = "def f(self, a, b):\n    self.assertTrue(a and b)\n" ++
        "    self.assertFalse(a or b)\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, splits, 2);
}

test "a javascript compound assert anchors at the call token" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "assert",
            .source = "function f(c, a, b) {\n    if (c) assert(a && b);\n}\n",
        },
        .{
            .expected = "assert",
            .source = "test(\"case\", () => assert(a && b));\n",
        },
        .{
            .expected = "assert",
            .source = "function f(a, b) {\n    return assert(a && b);\n}\n",
        },
        .{
            .expected = "assert",
            .source = "function f(a, b) {\n    const x = 1; assert(a && b);\n}\n",
        },
        .{
            .expected = "assert",
            .source = "function f(a, b) {\n    return assert.ok(a && b);\n}\n",
        },
    };

    for (cases) |case| {
        var findings = try testing.analyze(@This(), .javascript, case.source);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());

        const at = findings.span(0);

        try std.testing.expectEqualStrings(case.expected, case.source[at.offset..at.end()]);
    }
}

test "a javascript arrow expression inside an assertion does not split" {
    const quiet = "function f(a, b) {\n" ++
        "    assert(() => a && b);\n" ++
        "    assert(async () => a && b);\n" ++
        "    assert(x => a && b);\n" ++
        "    assert((() => a && b));\n" ++
        "    expect(() => a && b).toThrow();\n}\n";

    const splits = "function f(a, b, c) {\n" ++
        "    assert(a && (() => b && c));\n}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try expect_count(.javascript, splits, 1);
}

test "a javascript zero-argument non-truth matcher stays quiet" {
    const quiet = "test(\"a\", () => {\n" ++
        "    expect(a && b).toBeNull();\n" ++
        "    expect(a && b).toBeUndefined();\n" ++
        "    expect(a && b).toBeDefined();\n" ++
        "    expect(a && b).toBeNaN();\n" ++
        "    expect(a && b).toMatchSnapshot();\n" ++
        "    expect(a && b).toThrow();\n" ++
        "    expect(a && b).not.toBeNull();\n});\n";

    const splits = "test(\"a\", () => {\n" ++
        "    expect(a && b).toBeTruthy();\n" ++
        "    expect(a && b).toBeFalsy();\n" ++
        "    expect(a && b).toBeTrue();\n" ++
        "    expect(a && b).toBeFalse();\n" ++
        "    expect(a && b).toBe(true);\n" ++
        "    expect(a && b).toBe(false);\n});\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
    try expect_count(.typescript, splits, 6);
}

test "a typescript generic argument list with a comma keeps the full condition" {
    const source = "function f(a: number) {\n" ++
        "    assert(new Map<string, number>().size > 0 && a > 0);\n" ++
        "    assert(pick<string, number>(a) && a > 0);\n}\n";

    try expect_count(.typescript, source, 2);
}

test "a javascript invariant call with a compound condition splits" {
    const splits = "function f(a, b) {\n    invariant(a && b, \"message\");\n}\n";
    const quiet = "function f(a) {\n    invariant(a, \"message\");\n}\n";

    try expect_count(.javascript, splits, 1);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "a compound assert anchors at its call across zig, python, rust, go, and odin" {
    const cases = [_]struct {
        expected: []const u8,
        language: Language,
        source: []const u8,
    }{
        .{
            .expected = "assert",
            .language = .zig,
            .source = "fn f(c: bool, a: bool, b: bool) void {\n    if (c) assert(a and b);\n}\n",
        },
        .{
            .expected = "assert",
            .language = .zig,
            .source = "fn f(items: []const bool, b: bool) void {\n" ++
                "    for (items) |item| assert(item and b);\n}\n",
        },
        .{
            .expected = "assert",
            .language = .zig,
            .source = "fn f(a: bool, b: bool) void {\n    defer assert(a and b);\n}\n",
        },
        .{
            .expected = "testing",
            .language = .zig,
            .source = "const std = @import(\"std\");\nconst testing = std.testing;\n" ++
                "test \"a\" {\n    try testing.expect(a and b);\n}\n",
        },
        .{
            .expected = "assert",
            .language = .zig,
            .source = "fn f(a: bool, b: bool) void {\n    assert(a); assert(a and b);\n}\n",
        },
        .{
            .expected = "assert",
            .language = .python,
            .source = "def f(c, a, b):\n    if c: assert a and b\n",
        },
        .{
            .expected = "assert",
            .language = .rust,
            .source = "fn f(n: u32, a: bool, b: bool) {\n" ++
                "    match n { 1 => assert!(a && b), _ => {} }\n}\n",
        },
        .{
            .expected = "assert",
            .language = .go,
            .source = "package main\n\nfunc f(t *testing.T, c bool, a bool, b bool) {\n" ++
                "\tswitch { case c: assert.True(t, a && b) }\n}\n",
        },
        .{
            .expected = "assert",
            .language = .odin,
            .source = "package main\n\nf :: proc(c: bool, a: bool, b: bool) {\n" ++
                "\tif c do assert(a && b)\n}\n",
        },
    };

    for (cases) |case| {
        var findings = try testing.analyze(@This(), case.language, case.source);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());

        const at = findings.span(0);

        try std.testing.expectEqualStrings(case.expected, case.source[at.offset..at.end()]);
    }
}

test "prop_assert, testify Truef/Falsef, odin testing, and node assert.strict split" {
    const rust = "fn f(a: bool, b: bool, x: u32) {\n" ++
        "    prop_assert!(a && b);\n    prop_assert!(x > 0 && x < 9, \"x {}\", x);\n}\n";

    const go = "package main\n\nfunc f(t *testing.T, a bool, b bool) {\n" ++
        "\tassert.Truef(t, a && b, \"m\")\n\tassert.Falsef(t, a || b, \"m\")\n" ++
        "\tassert.Falsef(t, a && b, \"m\")\n}\n";

    const odin = "package main\n\nimport \"core:testing\"\n\n" ++
        "f :: proc(t: ^testing.T, a: bool, b: bool) {\n" ++
        "\tensure(a && b)\n\tassertf(a && b, \"m\")\n\ttesting.expect(t, a && b)\n}\n";

    const node = "const assert = require('node:assert');\n\n" ++
        "function f(a, b) {\n    assert.strict(a && b);\n    assert.strict.ok(a && b);\n}\n";

    try expect_count(.rust, rust, 2);
    try expect_count(.go, go, 2);
    try expect_count(.odin, odin, 3);
    try expect_count(.javascript, node, 2);
}

test "imported node assert functions and typescript type arguments split compound conditions" {
    const imported =
        \\import { ok, strictEqual } from 'node:assert';
        \\import check from 'node:assert/strict';
        \\import * as asserts from 'node:assert';
        \\
        \\function f(a, b) {
        \\    ok(a && b);
        \\    strictEqual(a && b, true);
        \\    strictEqual(a || b, false);
        \\    strictEqual(a && b, false);
        \\    check(a && b);
        \\    asserts.ok(a && b);
        \\    asserts.strict.ok(a && b);
        \\}
        \\
    ;

    const ts_typed =
        \\declare function assert<T>(value: T, message?: string): asserts value;
        \\
        \\function f(a: boolean, b: boolean) {
        \\    assert<boolean>(a && b);
        \\    expect<boolean>(a && b).toBe(true);
        \\    expect<boolean>(a && b).toBe(false);
        \\}
        \\
    ;

    try expect_count(.javascript, imported, 6);
    try expect_count(.typescript, ts_typed, 3);
}

test "a truth or boolean jest matcher splits conjunctions" {
    const splits = "test(\"boolean\", () => {\n" ++
        "    expect(a && b).toBe(false);\n" ++
        "    expect(a && b).toBeFalsy();\n" ++
        "    expect(a && b).toBeFalse();\n" ++
        "    expect(a && b).toEqual(false);\n" ++
        "    expect(a && b).toStrictEqual(false);\n" ++
        "    expect(a && b).not.toBeTruthy();\n" ++
        "    expect(a && b).not.toBe(true);\n" ++
        "    expect(a && b).not.toBe(false);\n});\n";

    try expect_count(.javascript, splits, 8);
}

test "a rust single-expression block or typescript cast wrapper peels before splitting" {
    const rust_splits = "fn f(a: bool, b: bool) {\n" ++
        "    assert!({ a && b });\n" ++
        "    assert!({ a && b }, \"both\");\n" ++
        "    debug_assert!({ a && b });\n}\n";

    const rust_quiet = "fn f(a: bool, b: bool) {\n" ++
        "    assert!({ prepare(); a && b });\n}\n";

    const ts_splits = "function f(a: boolean, b: boolean) {\n" ++
        "    assert((a && b) as boolean);\n" ++
        "    assert(<boolean>(a && b));\n" ++
        "    assert((a && b) satisfies boolean);\n" ++
        "    assert((a && b)!);\n}\n";

    try expect_count(.rust, rust_splits, 3);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try expect_count(.typescript, ts_splits, 4);
}

test "a truth matcher with a failure message or grouped boolean still splits" {
    const splits = "function run(a, b) {\n" ++
        "    expect(a && b).toBe(true, \"both hold\");\n" ++
        "    expect(a && b).toEqual(true, \"both hold\");\n" ++
        "    expect(a && b).toBe(false, \"not both\");\n" ++
        "    expect(a && b).toBe(true /* both */);\n" ++
        "    expect(a && b).toBe((true));\n" ++
        "    expect(a && b).toBeTruthy(\"both hold\");\n" ++
        "}\n";

    const quiet = "function run(a, b) {\n" ++
        "    expect(a && b).toBe(1, \"count\");\n" ++
        "    expect(a && b).toEqual(true || false, \"msg\");\n" ++
        "}\n";

    try expect_count(.javascript, splits, 6);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "TIGER-581 a negated disjunction with a conjunction inside it splits" {
    for ([_][]const u8{
        "self.assertFalse(opened and closed or ready)",
        "self.assertFalse(ready or opened and closed)",
        "self.assertFalse((opened and closed) or ready)",
        "assert not (opened and closed or ready)",
        "assert not (ready or opened and closed)",
        "assert not (ready or not opened and closed)",
    }) |statement| {
        try expect_python_count(1, statement);
    }

    for ([_][]const u8{
        "self.assertFalse(opened and closed)",
        "self.assertFalse(opened and (closed or ready))",
        "self.assertTrue(opened and closed or ready)",
        "assert not (opened and closed)",
        "assert opened and closed or ready",
        "assert not (opened if ready or closed else ready)",
    }) |statement| {
        try expect_python_count(0, statement);
    }
}

test "TIGER-742 a negated zig disjunction with a conjunction inside it splits" {
    for ([_]struct { []const u8, u32 }{
        .{ "assert(!(opened and closed or ready));", 1 },
        .{ "assert(!(ready or opened and closed));", 1 },
        .{ "assert(!(opened and closed));", 0 },
        .{ "assert(opened and closed or ready);", 0 },
    }) |row| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.print(
            "fn check(opened: bool, closed: bool, ready: bool) void {{\n    {s}\n}}\n",
            .{row[0]},
        );

        const source = writer.buffered();
        var findings = try testing.analyze(@This(), .zig, source);
        defer findings.deinit();

        try std.testing.expectEqual(row[1], findings.count());
    }
}

fn expect_python_count(expected: u32, statement: []const u8) !void {
    assert(expected <= 1);
    assert(statement.len > 0);

    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try writer.print(
        "class TestCase:\n    def test(self, opened, closed, ready):\n        {s}\n",
        .{statement},
    );

    const source = writer.buffered();
    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(expected, findings.count());
}

test "a matcher that claims falsity splits either operator" {
    const reported = "test(\"a\", () => {\n" ++
        "    expect(a || b).toBe(false);\n" ++
        "    expect(a || b).toBeFalsy();\n" ++
        "    expect(a || b).toBeFalse();\n" ++
        "    expect(a || b).toStrictEqual(false, \"none\");\n" ++
        "    expect(a || b).not.toBe(true);\n" ++
        "    expect(a || b).not.toBeTruthy();\n" ++
        "    expect(a && b).not.toBe(true);\n" ++
        "    expect(a && b).toBe(false);\n" ++
        "    expect(!(a && b)).toBe(false);\n" ++
        "    expect(!(a || b)).toBe(true);\n});\n";

    const quiet = "test(\"a\", () => {\n" ++
        "    expect(a || b).toBe(true);\n" ++
        "    expect(a || b).toBeTruthy();\n" ++
        "    expect(a || b).not.toBe(false);\n" ++
        "    expect(a || b).not.toBeFalsy();\n" ++
        "    expect(a || b).toBe(0);\n" ++
        "    expect(a || b).not.toBeNull();\n" ++
        "    expect(!(a || b)).toBe(false);\n" ++
        "    expect(!(a && b)).toBe(true);\n" ++
        "    expect(a || b).resolves.toBe(false);\n});\n";

    try expect_count(.typescript, reported, 10);
    try expect_count(.javascript, reported, 10);
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "a rust block behind unsafe, const, or a label is peeled" {
    const reported = "fn f(a: bool, b: bool) {\n    assert!(unsafe { READY && OPEN });\n" ++
        "    debug_assert!(unsafe { READY && OPEN }, \"both\");\n" ++
        "    assert!('check: { a && b });\n    assert!(const { A && B });\n" ++
        "    assert!(!unsafe { READY || OPEN });\n" ++
        "    assert!(unsafe { ({ READY && OPEN }) });\n}\n";

    const quiet = "fn f(a: bool, b: bool) {\n    assert!(unsafe { READY || OPEN });\n" ++
        "    assert!(unsafe { step(); READY && OPEN });\n" ++
        "    assert!(!unsafe { READY && OPEN });\n    assert!(unsafe { READY } || b);\n" ++
        "    assert!('check: { a || b });\n    assert!(unsafe { both(a && b) });\n}\n";

    try expect_count(.rust, reported, 6);
    try testing.expect_quiet(@This(), .rust, quiet);
}
