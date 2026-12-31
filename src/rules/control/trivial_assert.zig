const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const float_terms = @import("float_terms.zig");
const odin_types = @import("../odin_types.zig");
const python_markup = @import("python_markup.zig");
const rust_types = @import("../rust_types.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const PythonKind = scylla.python.Kind;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;

pub const Memo = struct {
    floats: float_terms.Memo,
    implemented: ?bool,

    pub const empty: Memo = .{ .floats = .empty, .implemented = null };
};

const IntType = struct {
    bits: ?u16,
    name: []const u8,
    signed: bool,
};

const MathBound = struct {
    kind: enum { max, min },
    int_type: IntType,
};

const CompareOp = enum {
    equal,
    greater,
    greater_equal,
    less,
    less_equal,
    not_equal,

    fn flip(operator: CompareOp) CompareOp {
        return switch (operator) {
            .equal => .equal,
            .greater => .less,
            .greater_equal => .less_equal,
            .less => .greater,
            .less_equal => .greater_equal,
            .not_equal => .not_equal,
        };
    }
};

const Comparison = struct {
    left: TokenRange,
    operator: CompareOp,
    right: TokenRange,
};

const Conditional = struct {
    condition: TokenRange,
    else_arm: TokenRange,
    then_arm: TokenRange,
};

const EvalFrame = union(enum) {
    conditional_cond: struct {
        else_arm: TokenRange,
        then_arm: TokenRange,
    },
    conditional_else: struct {
        expected: bool,
    },
    conditional_then: struct {
        else_arm: TokenRange,
    },
    conjunction: struct {
        all_true: bool,
        rest: TokenRange,
    },
    disjunction: struct {
        all_false: bool,
        rest: TokenRange,
    },
    negate,

    fn valid(frame: EvalFrame, token_count: u32) bool {
        return switch (frame) {
            .conditional_cond => |arms| arms.then_arm.end <= token_count and
                arms.else_arm.end <= token_count,
            .conditional_else, .negate => true,
            .conditional_then => |arm| arm.else_arm.end <= token_count,
            .conjunction => |state| state.rest.end <= token_count,
            .disjunction => |state| state.rest.end <= token_count,
        };
    }
};

const EvalStack = struct {
    count: u32,
    frames: [eval_depth_max]EvalFrame,

    fn pop(stack: *EvalStack) ?EvalFrame {
        assert(stack.count <= eval_depth_max);

        if (stack.count == 0) return null;

        stack.count -= 1;

        assert(stack.count < eval_depth_max);

        return stack.frames[stack.count];
    }

    fn push(stack: *EvalStack, frame: EvalFrame) bool {
        assert(stack.count <= eval_depth_max);

        if (stack.count == eval_depth_max) return false;

        stack.frames[stack.count] = frame;
        stack.count += 1;

        assert(stack.count <= eval_depth_max);

        return true;
    }
};

const EvalStep = union(enum) {
    done: ?bool,
    eval: TokenRange,
};

const Finding = enum {
    cannot_fail,
    cannot_hold,
    compares_identity,
    compares_itself,
};

const Lengths = enum {
    other,
    unsigned,
    word,
};

const Operand = struct {
    assertion: u32,
    name: u32,
};

const Piece = enum {
    empty,
    filled,
    opening,
    template,
};

const RustIntWidth = struct {
    bits: u16,
    digits: []const u8,
};

const TypedHelper = struct {
    leading: u32,
    name: []const u8,
};

const UnaryOp = enum {
    bit_not,
    minus,
    plus,
};

const LiteralValue = union(enum) {
    boolean: bool,
    integer: i128,
    negative_zero,
    null_value,
    string: []const u8,
    undefined_value,
};

const LocalHelper = enum {
    absent,
    comparing,
    other,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 5: \"Any assertion for which a static checking tool can " ++
                "prove that it can never fail or never hold violates this rule. (I.e., it is " ++
                "not possible to satisfy the rule by adding unhelpful \"assert(true)\" " ++
                "statements.)\"",
        },
    },
    .code = "TS049",
    .default_on = false,
    .description = "An assertion that cannot fail carries no information and hides the check it " ++
        "was meant to make.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "trivial-assert",
    .severity = .warning,
    .summary = "Do not write an assertion that cannot fail",
    .url = "",
};

const comparison_methods = [_][]const u8{
    "__eq__",
    "__ge__",
    "__gt__",
    "__le__",
    "__lt__",
    "__ne__",
};

const comparison_operators = [_][]const u8{
    "===",
    "!==",
    "==",
    "!=",
    ">=",
    "<=",
    ">",
    "<",
    " is not ",
    " is ",
};

const comparison_traits = [_][]const u8{ "Eq", "Ord", "PartialEq", "PartialOrd" };
const comptime_word = "comptime";
const counting_word = "len";
const definition_word = "def";
const equality_markers = [_][]const u8{ "Equal", "_eq", "_ne", "equal" };
const error_expectation_callees = [_][]const u8{
    "assertRaises",
    "assert_raises",
    "expectError",
    "raises",
    "throws",
};

const error_expectation_prefixes = [_][]const u8{ "assertRaises", "assert_raises" };
const eval_depth_max: u32 = 32;
const eval_step_max: u32 = 256;
const falsehoods = [_][]const u8{ "0", "false" };
const html_helpers = [_][]const u8{ "assertHTMLEqual", "assertHTMLNotEqual" };
const identity_helpers = [_][]const u8{ "assertIs", "assertIsNot" };
const identity_marker = "Same";
const identity_operators = [_][]const u8{ " is not ", " is " };
const implementation_target_word = "for";
const implementation_word = "impl";
const js_equality_matchers = [_][]const u8{ "toBe", "toEqual", "toStrictEqual" };
const js_error_expectation_matchers = [_][]const u8{
    "Throw",
    "throw",
    "throws",
    "toThrow",
    "toThrowError",
    "toThrowErrorMatchingInlineSnapshot",
    "toThrowErrorMatchingSnapshot",
    "toThrowMatching",
};

const js_error_callees = [_][]const u8{ "rejects", "throws" };
const js_falsy_matchers = [_][]const u8{ "toBeFalse", "toBeFalsy" };
const js_loose_zero_modules = [_][]const u8{ "chai", "vitest" };

const js_same_value_helpers = [_][]const u8{
    "deepStrictEqual",
    "notDeepStrictEqual",
    "notStrictEqual",
    "strictEqual",
};

const js_strict_bool_matchers = [_][]const u8{ "toBeFalse", "toBeTrue" };
const js_truthy_matchers = [_][]const u8{ "toBeTrue", "toBeTruthy" };
const json_helpers = [_][]const u8{ "assertJSONEqual", "assertJSONNotEqual" };
const json_stack_max: u32 = 32;
const known_assertion_receivers = [_][]const u8{ "assert", "testing", "unittest" };
const negation_property = "not";
const names_per_type_max: u32 = 64;
const namesake_count_max: u32 = 64;
const number_suffixes = "eEjJ";
const odin_equality_helper = "expect_value";
const operand_openers = [_][]const u8{ "!=", ",", "<", "<=", "=", "==", ">=", "||" };
const operators_fixed_on_nan = [_][]const u8{ ">", "<" };
const plain_equality_helpers = [_][]const u8{
    "Equal",
    "EqualValues",
    "NotEqual",
    "NotEqualValues",
    "assertEqual",
    "assertEquals",
    "assertIs",
    "assertIsNot",
    "assertMultiLineEqual",
    "assertNotEqual",
    "assertNotEquals",
    "assertSequenceEqual",
    "assert_array_equal",
    "assert_eq",
    "assert_equal",
    "assert_ne",
    "assert_not_equal",
    "debug_assert_eq",
    "debug_assert_ne",
    "deepEqual",
    "deepStrictEqual",
    "equal",
    "expectEqual",
    "expectEqualDeep",
    "expectEqualSentinel",
    "expectEqualSlices",
    "expectEqualStrings",
    "expect_value",
    "notDeepEqual",
    "notDeepStrictEqual",
    "notEqual",
    "notStrictEqual",
    "prop_assert_eq",
    "prop_assert_ne",
    "strictEqual",
};

const python_almost_equal_helpers = [_][]const u8{
    "assertAlmostEqual",
    "assertAlmostEquals",
    "assertNotAlmostEqual",
    "assertNotAlmostEquals",
    "assert_almost_equal",
    "assert_array_almost_equal",
};

const python_falsehoods = [_][]const u8{ "False", "None" };
const python_receiver_parameters = [_][]const u8{ "cls", "self" };
const python_truths = [_][]const u8{ "...", "Ellipsis", "True" };
const quote_bytes = "\"'";
const raw_prefixes = "rR";
const radix_markers = "bBoOxX";
const rust_counted_types = [_][]const u8{
    "BTreeMap",
    "BTreeSet",
    "BinaryHeap",
    "HashMap",
    "HashSet",
    "LinkedList",
    "String",
    "Vec",
    "VecDeque",
    "str",
};

const rust_int_widths = [_]RustIntWidth{
    .{ .bits = 8, .digits = "8" },
    .{ .bits = 16, .digits = "16" },
    .{ .bits = 32, .digits = "32" },
    .{ .bits = 64, .digits = "64" },
    .{ .bits = 128, .digits = "128" },
};

const settled_properties = [_][]const u8{ "rejects", "resolves" };
const relative_gap_min: u128 = 1000;
const sign_bytes = "+-";
const sign_words = [_][]const u8{ "+", "-" };
const template_prefixes = "tT";
const test_harness_parameters = [_][]const u8{ "t", "tb" };
const truths = [_][]const u8{ "1", "true" };
const wrap_depth_max: u32 = 16;
const xml_helpers = [_][]const u8{ "assertXMLEqual", "assertXMLNotEqual" };

const typed_helpers = [_]TypedHelper{
    .{ .leading = 1, .name = "expectEqualSlices" },
    .{ .leading = 2, .name = "expectEqualSentinel" },
};

pub fn run(context: *const Context, sink: *Sink) void {
    var memo: Memo = .empty;

    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        if (!support.asserts_at(context, index)) continue;
        if (support.matches_through_a_receiver(context, index)) continue;

        const condition = condition_of(context, index) orelse continue;
        if (condition.start >= condition.end) continue;

        const span = stream.span_of_range(
            context.tokens,
            .{ .start = condition.start, .until = condition.end },
        );

        assert(condition.end <= context.tokens.len);
        assert(span.end() <= context.source.len);

        const finding = finding_of(context, index, condition, &memo) orelse continue;
        if (runs_code_of_its_own(context, condition, finding, &memo)) continue;

        const message = switch (finding) {
            .cannot_fail => "the assertion cannot fail",
            .cannot_hold => "the assertion cannot hold",
            .compares_identity, .compares_itself => "the assertion compares a term with itself",
        };

        sink.report(span, message);
    }
}

pub fn proves_cannot_fail(context: *const Context, index: u32, memo: *Memo) bool {
    assert(index < context.tokens.len);

    if (support.matches_through_a_receiver(context, index)) return false;

    const condition = condition_of(context, index) orelse return false;
    if (condition.start >= condition.end) return false;

    assert(condition.start > index);
    assert(condition.end <= context.tokens.len);

    const finding = finding_of(context, index, condition, memo) orelse return false;
    if (runs_code_of_its_own(context, condition, finding, memo)) return false;

    return switch (finding) {
        .cannot_fail, .compares_identity, .compares_itself => true,
        .cannot_hold => false,
    };
}

fn condition_of(context: *const Context, index: u32) ?TokenRange {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return statement_tuple(context, index) orelse
        asserted_generator(context, index) orelse
        support.assert_condition(context, index);
}

fn asserted_generator(context: *const Context, index: u32) ?TokenRange {
    assert(index < context.tokens.len);

    if (context.front.language != .python) return null;

    const arguments = support.assert_arguments(context, index) orelse return null;

    assert(arguments.start < arguments.end);
    assert(arguments.end <= context.tokens.len);

    if (!is_a_generator(context, arguments)) return null;
    return arguments;
}

fn is_a_generator(context: *const Context, operand: TokenRange) bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    if (context.front.language != .python) return false;
    if (!context.tokens[operand.start].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(operand.start) orelse return false;
    if (close != operand.end - 1) return false;

    var index = operand.start + 1;

    for (operand.start..operand.end) |_| {
        if (index >= close) break;
        if (context.tokens[index].is_keyword(.loop)) return true;

        index = @max(index, context.pairs.partner_of(index) orelse index) + 1;
    }

    return false;
}

fn statement_tuple(context: *const Context, index: u32) ?TokenRange {
    assert(index < context.tokens.len);

    if (!opens_an_assert_statement(context, index)) return null;

    const open = index + 1;
    if (open >= context.tokens.len) return null;
    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    const line = support.statement_code_end(context, open);

    assert(close > open);

    if (close >= line) return null;

    if (close + 1 < line) {
        if (!context.tokens[close + 1].is_punctuation(.comma)) return null;
    }

    const group: TokenRange = .{ .end = close + 1, .start = open };
    if (!forms_a_tuple(context, group)) return null;
    return group;
}

fn opens_an_assert_statement(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .python) return false;

    const kind = context.tokens[index].exact_kind(PythonKind) orelse return false;
    const opens = kind == .assert_keyword;

    if (opens) assert(context.tokens[index].is_keyword(.assert));

    return opens;
}

fn forms_a_tuple(context: *const Context, group: TokenRange) bool {
    assert(group.start + 1 < group.end);
    assert(context.tokens[group.start].is_punctuation(.paren_open));

    if (group.start + 2 == group.end) return true;

    const inside: TokenRange = .{ .end = group.end - 1, .start = group.start + 1 };

    return control.top_level_punctuation(context, inside, .comma) != null;
}

pub fn compares_a_term_with_itself(context: *const Context, index: u32, memo: *Memo) bool {
    assert(index < context.tokens.len);

    const condition = support.assert_condition(context, index) orelse return false;
    if (condition.start >= condition.end) return false;
    if (support.matches_through_a_receiver(context, index)) return false;

    assert(condition.start > index);
    assert(condition.end <= context.tokens.len);

    const finding = finding_of(context, index, condition, memo) orelse return false;

    return switch (finding) {
        .cannot_fail, .cannot_hold => false,
        .compares_identity, .compares_itself => !runs_code_of_its_own(
            context,
            condition,
            finding,
            memo,
        ),
    };
}

fn finding_of(
    context: *const Context,
    index: u32,
    condition: TokenRange,
    memo: *Memo,
) ?Finding {
    assert(index <= context.tokens.len);
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    if (chains_a_matcher(context, index)) {
        return matcher_finding(context, index, condition, range_text(context, condition));
    }

    const helper = support.assertion_helper_name(context, index);

    if (names_an_equality_helper(helper)) {
        return equality_finding(context, index, condition, memo);
    }

    if (!support.is_condition_helper(helper)) return null;
    if (passes_a_number_after(context, index, condition)) return null;

    if (truth_of(context, index, condition)) |truth| {
        if (truth == support.is_falsehood_helper(helper)) return .cannot_hold;
        return .cannot_fail;
    }

    const compared = peel_parens_and_comptime(context, condition) orelse condition;

    return self_comparison(context, index, compared, memo);
}

fn names_an_equality_helper(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (names_an_identity_helper(name)) return true;
    if (std.mem.eql(u8, name, odin_equality_helper)) return true;

    for (equality_markers) |marker| {
        if (scan.find(&.{ .haystack = name, .needle = marker }) == null) continue;

        assert(name.len >= marker.len);

        return true;
    }

    return false;
}

fn is_inequality_helper(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, name, "not")) return true;
    if (std.mem.startsWith(u8, name, "Not")) return true;
    if (std.mem.endsWith(u8, name, "_ne")) return true;
    if (scan.find(&.{ .haystack = name, .needle = "Not" }) != null) return true;
    return scan.find(&.{ .haystack = name, .needle = "_not_" }) != null;
}

fn names_an_identity_helper(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&identity_helpers, name)) return true;
    return scan.find(&.{ .haystack = name, .needle = identity_marker }) != null;
}

fn chains_a_matcher(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    const arguments = support.assert_arguments(context, index) orelse return false;

    assert(arguments.start < arguments.end);
    assert(arguments.end <= context.tokens.len);

    if (arguments.end >= context.tokens.len) return false;
    return context.tokens[arguments.end].is_punctuation(.dot);
}

fn matcher_finding(
    context: *const Context,
    index: u32,
    condition: TokenRange,
    expected: []const u8,
) ?Finding {
    assert(index < context.tokens.len);
    assert(condition.start < condition.end);

    const arguments = support.assert_arguments(context, index) orelse return null;
    var dot = arguments.end;
    var not_negated = false;

    const chained = dot + 2 < context.tokens.len and
        context.tokens[dot + 1].kind == .identifier and
        context.tokens[dot + 2].is_punctuation(.dot);

    if (chained) {
        const property = context.text(context.tokens[dot + 1]);
        if (scan.word_in(&settled_properties, property)) return null;

        if (std.mem.eql(u8, property, negation_property)) {
            not_negated = true;
            dot += 2;
        }
    }

    if (dot + 2 >= context.tokens.len) return null;
    if (context.tokens[dot + 1].kind != .identifier) return null;
    if (!context.tokens[dot + 2].is_punctuation(.paren_open)) return null;

    const matcher = context.text(context.tokens[dot + 1]);
    const end = context.pairs.partner_of(dot + 2) orelse return null;

    assert(end > dot + 2);

    const argument_range = trim_significant(context, .{ .end = end, .start = dot + 3 }) orelse {
        return zero_argument_matcher_finding(context, &.{
            .condition = condition,
            .index = index,
            .matcher = matcher,
            .not_negated = not_negated,
        });
    };

    const argument_text = range_text(context, argument_range);

    const repeated = expected.len > 0 and
        std.mem.findScalar(u8, expected, '(') == null and
        std.mem.eql(u8, argument_text, expected);

    if (repeated) return .compares_itself;

    if (!scan.word_in(&js_equality_matchers, matcher)) return null;

    const equal = literal_pair_equal(context, .{
        .left = condition,
        .right = argument_range,
        .strict = true,
    }) orelse return null;

    const holds = if (not_negated) !equal else equal;

    if (!holds) {
        if (inside_error_expectation(context, index)) return null;
    }

    return if (holds) .cannot_fail else .cannot_hold;
}

fn zero_argument_matcher_finding(
    context: *const Context,
    options: *const struct {
        condition: TokenRange,
        index: u32,
        matcher: []const u8,
        not_negated: bool,
    },
) ?Finding {
    assert(options.condition.start < options.condition.end);
    assert(options.index < context.tokens.len);

    const is_truthy = scan.word_in(&js_truthy_matchers, options.matcher);

    if (!is_truthy) {
        const is_falsy = scan.word_in(&js_falsy_matchers, options.matcher);
        if (!is_falsy) return null;
    }

    const actual = if (scan.word_in(&js_strict_bool_matchers, options.matcher))
        js_strict_bool_match(context, options.condition, is_truthy)
    else
        js_truthiness_match(context, options.condition, is_truthy);

    const base = actual orelse return null;
    const holds = if (options.not_negated) !base else base;

    if (!holds) {
        if (inside_error_expectation(context, options.index)) return null;
    }

    return if (holds) .cannot_fail else .cannot_hold;
}

fn js_strict_bool_match(context: *const Context, range: TokenRange, want_true: bool) ?bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const value = parse_literal_value(context, range) orelse return null;

    return switch (value) {
        .boolean => |flag| flag == want_true,
        .integer, .negative_zero, .null_value, .string, .undefined_value => false,
    };
}

fn js_truthiness_match(context: *const Context, range: TokenRange, want_truthy: bool) ?bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const value = parse_literal_value(context, range) orelse return null;

    const truthy = switch (value) {
        .boolean => |flag| flag,
        .integer => |number| number != 0,
        .negative_zero, .null_value, .undefined_value => false,
        .string => |content| content.len > 0,
    };

    return truthy == want_truthy;
}

fn equality_finding(
    context: *const Context,
    index: u32,
    condition: TokenRange,
    memo: *Memo,
) ?Finding {
    assert(index < condition.start);
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    const helper = support.assertion_helper_name(context, index);
    const arguments = support.assert_arguments(context, index) orelse return null;
    if (!context.tokens[arguments.start].is_punctuation(.paren_open)) return null;

    const group: scylla.Brackets.Range = .{ .first = arguments.start, .last = arguments.end - 1 };
    const start = past_leading_arguments(context, group, &.{
        .helper = helper,
        .start = condition.start,
    }) orelse return null;

    const first = argument_from(context, group, start) orelse return null;
    if (first.end >= group.last) return null;

    const second = argument_from(context, group, first.end + 1) orelse return null;
    const expected = range_text(context, first);
    const actual = range_text(context, second);

    if (expected.len == 0) return null;
    if (std.mem.findScalar(u8, expected, '(') != null) return null;

    const local = local_helper_of(context, index, helper);
    if (local == .other) return null;

    const parses = context.front.language == .python and is_parsing_equality_helper(helper);

    if (parses) {
        return parsing_equality_finding(context, helper, .{ .first = first, .second = second });
    }

    if (std.mem.eql(u8, expected, actual)) {
        if (names_an_identity_helper(helper)) return .compares_identity;

        if (!is_script(context)) {
            const operand: float_terms.Operand = .{ .assertion = index, .range = first };
            if (float_terms.admits_nan(context, &memo.floats, operand)) return null;
        }

        return .compares_itself;
    }

    const plain = local == .comparing or scan.word_in(&plain_equality_helpers, helper);
    const nearly_equal = local == .absent and scan.word_in(&python_almost_equal_helpers, helper);
    const equal = if (nearly_equal)
        almost_equal(context, .{ .first = first, .group = group, .second = second })
    else if (plain)
        literal_pair_equal(context, .{
            .left = first,
            .right = second,
            .strict = compares_strictly(context, helper),
        })
    else
        null;

    if (equal == null) return null;

    if (equal.? != is_inequality_helper(helper)) return .cannot_fail;
    if (inside_error_expectation(context, index)) return null;

    return .cannot_hold;
}

fn almost_equal(
    context: *const Context,
    options: struct { first: TokenRange, group: scylla.Brackets.Range, second: TokenRange },
) ?bool {
    assert(options.first.end <= options.second.start);
    assert(options.second.end <= options.group.last);

    if (options.second.end + 1 < options.group.last) return null;

    const left = parse_literal_int(context, options.first) orelse return null;
    const right = parse_literal_int(context, options.second) orelse return null;
    if (left == right) return true;

    const gap = std.math.sub(i128, left, right) catch |err| switch (err) {
        error.Overflow => return null,
    };

    const limit = @divFloor(@max(@abs(left), @abs(right)), relative_gap_min);
    if (@abs(gap) <= limit) return null;
    return false;
}

fn compares_strictly(context: *const Context, helper: []const u8) bool {
    assert(helper.len > 0);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return switch (context.front.language) {
        .javascript, .typescript => scan.word_in(&js_same_value_helpers, helper),
        .python => false,
        else => true,
    };
}

fn is_parsing_equality_helper(helper: []const u8) bool {
    assert(helper.len > 0);

    if (scan.word_in(&html_helpers, helper)) return true;
    if (scan.word_in(&json_helpers, helper)) return true;
    return scan.word_in(&xml_helpers, helper);
}

fn parsing_equality_finding(
    context: *const Context,
    helper: []const u8,
    pair: struct { first: TokenRange, second: TokenRange },
) ?Finding {
    assert(context.front.language == .python);
    assert(pair.first.start < pair.first.end);
    assert(pair.second.start < pair.second.end);
    assert(helper.len > 0);

    if (!std.mem.eql(u8, range_text(context, pair.first), range_text(context, pair.second))) {
        return null;
    }

    if (is_inequality_helper(helper)) {
        if (scan.word_in(&json_helpers, helper)) {
            if (std.mem.find(u8, range_text(context, pair.first), "NaN") != null) return null;
        }

        return .compares_itself;
    }

    const content = plain_string_content(context, pair.first) orelse return null;

    const valid = if (scan.word_in(&json_helpers, helper))
        is_valid_json(content)
    else if (scan.word_in(&html_helpers, helper))
        python_markup.parses_as_html(content)
    else
        python_markup.parses_as_xml(content);

    return if (valid) .compares_itself else null;
}

fn inside_error_expectation(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    var held = context.front.enclosing(.call, offset);

    for (0..context.front.node_count()) |_| {
        const view = held orelse break;

        if (view.span().offset < offset) {
            if (call_expects_error(context, view, offset)) return true;
        }

        held = view.ancestor_of(.call);
    }

    if (context.front.language == .python) return inside_python_error_with(context, offset);
    return false;
}

fn is_error_expectation_name(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&error_expectation_callees, name)) return true;

    for (error_expectation_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }

    return false;
}

fn call_expects_error(context: *const Context, view: View, offset: u32) bool {
    assert(view.category() == .call);
    assert(offset < context.source.len);

    const call = view.as_call() orelse return false;
    const name_token = call.name_token() orelse return false;
    const name = context.front_text(name_token);

    if (!is_script(context)) return is_error_expectation_name(name);

    const receiver = call.receiver() orelse return is_error_expectation_name(name);

    if (!receiver.span().contains(offset)) {
        return is_error_expectation_name(name) or scan.word_in(&js_error_callees, name);
    }

    if (!scan.word_in(&js_error_expectation_matchers, name)) return false;
    return !chain_is_negated(context, receiver);
}

fn is_script(context: *const Context) bool {
    assert(context.tokens.len <= std.math.maxInt(u32));

    return switch (context.front.language) {
        .javascript, .typescript => true,
        else => false,
    };
}

fn chain_is_negated(context: *const Context, view: View) bool {
    assert(view == .javascript);
    assert(view.span().end() <= context.source.len);

    var current = view.javascript;

    for (0..wrap_depth_max) |_| {
        const member = current.as_member() orelse return false;
        const property = member.property() orelse return false;
        if (std.mem.eql(u8, property.text(context.source), negation_property)) return true;

        current = member.object() orelse return false;
    }

    return false;
}

fn inside_python_error_with(context: *const Context, offset: u32) bool {
    assert(context.front.language == .python);
    assert(offset < context.source.len);

    var held = context.front.enclosing(.block, offset);

    for (0..context.front.node_count()) |_| {
        const view = held orelse break;
        const kind = view.python.kind();

        held = view.ancestor_of(.block);

        if (kind != .with) {
            if (kind != .async_with) continue;
        }

        const body = view.python.child_first_of(.block) orelse continue;
        if (!body.span().contains(offset)) continue;

        var items = view.python.children_of(.with_item);

        for (0..items.remaining) |_| {
            const item = items.next() orelse break;

            if (python_with_item_expects_error(context, item)) return true;
        }
    }

    return false;
}

fn python_with_item_expects_error(context: *const Context, item: scylla.python.View) bool {
    assert(context.front.language == .python);
    assert(item.kind() == .with_item);

    var expression = item.child_first() orelse return false;

    for (0..wrap_depth_max) |_| {
        const kind = expression.kind();

        if (kind != .await) {
            if (kind != .parenthesized) break;
        }

        expression = expression.child_first() orelse return false;
    }

    if (expression.kind() != .call) return false;

    const call_view: View = .{ .python = expression };
    const call = call_view.as_call() orelse return false;
    const name_token = call.name_token() orelse return false;

    return is_error_expectation_name(context.front_text(name_token));
}

fn local_helper_of(context: *const Context, index: u32, helper: []const u8) LocalHelper {
    assert(index < context.tokens.len);
    assert(helper.len > 0);

    if (callee_is_known_assertion_module(context, index)) return .absent;

    var namesakes = context.nodes().nodes_of(&.{ .category = .function, .name = helper });
    var found: LocalHelper = .absent;

    for (0..context.front.node_count()) |_| {
        const view = namesakes.next() orelse break;
        const function = view.as_function() orelse continue;
        if (helper_compares_inputs_directly(context, function)) return .comparing;

        found = .other;
    }

    return found;
}

fn callee_is_known_assertion_module(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const tokens = context.tokens;

    if (index + 2 < tokens.len) {
        if (tokens[index + 1].is_punctuation(.dot)) {
            if (scan.word_in(&known_assertion_receivers, context.text(tokens[index]))) return true;
        }
    }

    if (index >= 2) {
        if (tokens[index - 1].is_punctuation(.dot)) {
            if (scan.word_in(&known_assertion_receivers, context.text(tokens[index - 2]))) {
                return true;
            }
        }
    }

    return false;
}

fn helper_compares_inputs_directly(context: *const Context, function: View.Function) bool {
    assert(function.view.index() < context.front.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const pair = helper_value_parameters(context, function) orelse return false;
    const body = function.body() orelse return false;
    const start = context.lexer_index_from(body.span().offset);
    const stop = context.lexer_index_from(body.span().end());
    if (start >= stop) return false;

    if (parameter_reassigned_in(context, .{ .start = start, .stop = stop }, pair[0])) return false;
    if (parameter_reassigned_in(context, .{ .start = start, .stop = stop }, pair[1])) return false;
    if (body_compares_pair(context, .{ .start = start, .stop = stop }, &pair)) return true;
    return body_forwards_pair(context, .{ .start = start, .stop = stop }, &pair);
}

fn helper_value_parameters(context: *const Context, function: View.Function) ?[2][]const u8 {
    assert(function.view.index() < context.front.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var parameters = function.parameters();
    var found: [2][]const u8 = undefined;
    var count: u32 = 0;
    var ordinal: u32 = 0;

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        if (parameter.variadic) break;

        const name_token = parameter.name orelse {
            ordinal += 1;

            continue;
        };

        const name = context.front_text(name_token);

        if (ordinal == 0) {
            const is_receiver = context.front.language == .python and
                scan.word_in(&python_receiver_parameters, name);

            if (is_receiver) {
                ordinal += 1;

                continue;
            }

            const is_go_or_odin = context.front.language == .go or
                context.front.language == .odin;

            if (is_go_or_odin) {
                if (scan.word_in(&test_harness_parameters, name)) {
                    ordinal += 1;

                    continue;
                }
            }
        }

        if (context.front.language == .zig) {
            if (parameter.type_span) |type_span| {
                if (std.mem.eql(u8, scan.trim_ascii(context.span_text(type_span)), "type")) {
                    ordinal += 1;

                    continue;
                }
            }
        }

        found[count] = name;
        count += 1;
        ordinal += 1;

        if (count == 2) return found;
    }

    return null;
}

fn parameter_reassigned_in(
    context: *const Context,
    bounds: struct { start: u32, stop: u32 },
    name: []const u8,
) bool {
    assert(bounds.start < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;
    var paren_depth: u32 = 0;

    for (bounds.start..bounds.stop) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        if (token.is_punctuation(.paren_open)) {
            paren_depth += 1;

            continue;
        }

        if (token.is_punctuation(.paren_close)) {
            paren_depth -|= 1;

            continue;
        }

        if (paren_depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        if (index > bounds.start) {
            if (tokens[index - 1].is_punctuation(.dot)) continue;
        }

        if (is_lhs_of_assignment(context, .{ .ident = index, .stop = bounds.stop })) return true;
    }

    return false;
}

fn is_lhs_of_assignment(context: *const Context, bounds: struct { ident: u32, stop: u32 }) bool {
    assert(bounds.ident < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;

    for (bounds.ident + 1..bounds.stop) |position| {
        const token = tokens[position];
        if (token.kind == .comment) continue;
        if (token.is_punctuation(.assign)) return true;

        const text = context.text(token);
        if (std.mem.eql(u8, text, ":=")) return true;

        if (position == bounds.ident + 1) {
            if (is_compound_assign(token, text)) return true;
        }

        if (token.is_punctuation(.comma)) continue;
        if (token.kind == .identifier) continue;
        return false;
    }

    return false;
}

fn is_compound_assign(token: Token, text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (token.kind != .punctuation) return false;
    if (text.len < 2) return false;
    if (text[text.len - 1] != '=') return false;

    const first = text[0];

    return first != '=' and first != '!' and first != '<' and first != '>';
}

fn body_compares_pair(
    context: *const Context,
    bounds: struct { start: u32, stop: u32 },
    pair: *const [2][]const u8,
) bool {
    assert(bounds.start < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;

    for (bounds.start..bounds.stop) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        var rhs_from = index + 1;

        const is_equality_op = token.is_punctuation(.equal) or
            token.is_punctuation(.not_equal);
        const is_python_is = context.front.language == .python and
            token.is_keyword(.other) and
            std.mem.eql(u8, context.text(token), "is");

        if (!is_equality_op) {
            if (!is_python_is) continue;
        }

        if (is_python_is) {
            const after = next_significant_index(tokens, .{
                .start = rhs_from,
                .stop = bounds.stop,
            }) orelse continue;

            if (tokens[after].is_punctuation(.bang)) rhs_from = after + 1;
        }

        const lhs = significant_index_previous(tokens, .{
            .before = index,
            .start = bounds.start,
        }) orelse continue;

        const rhs = next_significant_index(tokens, .{
            .start = rhs_from,
            .stop = bounds.stop,
        }) orelse continue;

        if (!is_bare_identifier_at(context, .{
            .index = lhs,
            .start = bounds.start,
            .stop = bounds.stop,
        })) continue;

        if (!is_bare_identifier_at(context, .{
            .index = rhs,
            .start = bounds.start,
            .stop = bounds.stop,
        })) continue;

        const left = context.text(tokens[lhs]);
        const right = context.text(tokens[rhs]);

        if (std.mem.eql(u8, left, pair.*[0])) {
            if (std.mem.eql(u8, right, pair.*[1])) return true;
        }

        if (std.mem.eql(u8, left, pair.*[1])) {
            if (std.mem.eql(u8, right, pair.*[0])) return true;
        }
    }

    return false;
}

fn is_bare_identifier_at(
    context: *const Context,
    bounds: struct { index: u32, start: u32, stop: u32 },
) bool {
    assert(bounds.start <= bounds.index);
    assert(bounds.index < bounds.stop);

    const tokens = context.tokens;
    if (tokens[bounds.index].kind != .identifier) return false;

    if (significant_index_previous(tokens, .{
        .before = bounds.index,
        .start = bounds.start,
    })) |before| {
        if (tokens[before].is_punctuation(.dot)) return false;
        if (std.mem.eql(u8, context.text(tokens[before]), "::")) return false;
    }

    if (next_significant_index(tokens, .{
        .start = bounds.index + 1,
        .stop = bounds.stop,
    })) |after| {
        const token = tokens[after];
        if (token.is_punctuation(.dot)) return false;
        if (token.is_punctuation(.paren_open)) return false;
        if (token.is_punctuation(.bracket_open)) return false;
        if (std.mem.eql(u8, context.text(token), "::")) return false;
    }

    return true;
}

fn body_forwards_pair(
    context: *const Context,
    bounds: struct { start: u32, stop: u32 },
    pair: *const [2][]const u8,
) bool {
    assert(bounds.start < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;

    for (bounds.start..bounds.stop) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        if (token.kind != .identifier) {
            if (!token.is_keyword(.assert)) continue;
        }

        const name = context.text(token);

        if (!names_an_equality_helper(name)) {
            if (!std.mem.eql(u8, name, "eql")) continue;
        }

        var open = next_significant_index(tokens, .{
            .start = index + 1,
            .stop = bounds.stop,
        }) orelse continue;

        if (tokens[open].is_punctuation(.bang)) {
            open = next_significant_index(tokens, .{
                .start = open + 1,
                .stop = bounds.stop,
            }) orelse continue;
        }

        if (!tokens[open].is_punctuation(.paren_open)) continue;

        const close = context.pairs.partner_of(open) orelse continue;
        if (close >= bounds.stop) continue;

        if (call_forwards_pair(context, .{ .close = close, .open = open }, pair)) return true;
    }

    return false;
}

fn call_forwards_pair(
    context: *const Context,
    bounds: struct { close: u32, open: u32 },
    pair: *const [2][]const u8,
) bool {
    assert(bounds.open < bounds.close);
    assert(bounds.close < context.tokens.len);

    const group: scylla.Brackets.Range = .{ .first = bounds.open, .last = bounds.close };
    var cursor = bounds.open + 1;
    var seen_first = false;
    var seen_second = false;

    for (bounds.open + 1..bounds.close) |_| {
        if (cursor >= bounds.close) break;

        const argument = argument_from(context, group, cursor) orelse break;

        if (bare_identifier_in(context, argument)) |ident| {
            if (std.mem.eql(u8, ident, pair.*[0])) seen_first = true;
            if (std.mem.eql(u8, ident, pair.*[1])) seen_second = true;
        }

        cursor = argument.end + 1;
    }

    return seen_first and seen_second;
}

fn bare_identifier_in(context: *const Context, range: TokenRange) ?[]const u8 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var inner = peel_parens_only(context, range) orelse return null;

    const borrows = context.front.language == .rust and
        context.tokens[inner.start].is_punctuation(.ampersand);

    if (borrows) {
        inner.start += 1;

        const borrows_mutably = inner.start < inner.end and
            std.mem.eql(u8, context.text(context.tokens[inner.start]), "mut");

        if (borrows_mutably) {
            inner.start += 1;
        }

        inner = trim_significant(context, inner) orelse return null;
    }

    if (inner.start + 1 != inner.end) return null;
    if (context.tokens[inner.start].kind != .identifier) return null;
    return context.text(context.tokens[inner.start]);
}

fn next_significant_index(tokens: []const Token, bounds: struct { start: u32, stop: u32 }) ?u32 {
    assert(bounds.start <= bounds.stop);
    assert(bounds.stop <= tokens.len);

    for (bounds.start..bounds.stop) |position| {
        const token = tokens[position];
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        return @intCast(position);
    }

    return null;
}

fn significant_index_previous(
    tokens: []const Token,
    bounds: struct { before: u32, start: u32 },
) ?u32 {
    assert(bounds.start <= bounds.before);
    assert(bounds.before <= tokens.len);

    var cursor = bounds.before;

    for (bounds.start..bounds.before) |_| {
        cursor -= 1;

        const token = tokens[cursor];
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        assert(cursor >= bounds.start);
        assert(cursor < bounds.before);

        return cursor;
    }

    return null;
}

fn literal_pair_equal(
    context: *const Context,
    options: struct { left: TokenRange, right: TokenRange, strict: bool },
) ?bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const left = parse_literal_value(context, options.left) orelse return null;
    const right = parse_literal_value(context, options.right) orelse return null;

    if (std.meta.activeTag(left) == std.meta.activeTag(right)) {
        return switch (left) {
            .boolean => |value| value == right.boolean,
            .integer => |value| value == right.integer,
            .negative_zero, .null_value, .undefined_value => true,
            .string => |value| std.mem.eql(u8, value, right.string),
        };
    }

    if (is_zero(&left)) {
        if (is_zero(&right)) {
            if (!options.strict) return true;
            return if (compares_zeros_loosely(context)) null else false;
        }
    }

    if (options.strict) return false;

    if (is_nullish(&left)) {
        if (is_nullish(&right)) return true;
    }

    return null;
}

fn is_nullish(value: *const LiteralValue) bool {
    return switch (value.*) {
        .null_value, .undefined_value => true,
        .boolean, .integer, .negative_zero, .string => false,
    };
}

fn is_zero(value: *const LiteralValue) bool {
    return switch (value.*) {
        .integer => |number| number == 0,
        .negative_zero => true,
        .boolean, .null_value, .string, .undefined_value => false,
    };
}

fn compares_zeros_loosely(context: *const Context) bool {
    assert(is_script(context));
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens) |token| {
        if (token.kind != .string) continue;

        const quoted = context.text(token);
        if (quoted.len < 2) continue;
        if (scan.word_in(&js_loose_zero_modules, quoted[1 .. quoted.len - 1])) return true;
    }

    return false;
}

fn parse_literal_value(context: *const Context, range: TokenRange) ?LiteralValue {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_and_comptime(context, range) orelse return null;

    if (parse_literal_int(context, inner)) |number| {
        const signed = number == 0 and is_script(context) and
            std.mem.eql(u8, context.text(context.tokens[inner.start]), "-");

        if (signed) return .negative_zero;
        return .{ .integer = number };
    }

    if (inner.start + 1 == inner.end) {
        const token = context.tokens[inner.start];
        const text = context.text(token);

        const is_true = std.mem.eql(u8, text, "true") or
            (context.front.language == .python and std.mem.eql(u8, text, "True"));

        if (is_true) {
            return .{ .boolean = true };
        }

        const is_false = std.mem.eql(u8, text, "false") or
            (context.front.language == .python and std.mem.eql(u8, text, "False"));

        if (is_false) {
            return .{ .boolean = false };
        }

        if (is_script(context)) {
            if (std.mem.eql(u8, text, "undefined")) return .undefined_value;
        }

        const is_null = std.mem.eql(u8, text, "null") or
            std.mem.eql(u8, text, "nil") or
            (context.front.language == .python and std.mem.eql(u8, text, "None"));

        if (is_null) {
            return .null_value;
        }
    }

    if (plain_string_content(context, inner)) |content| return .{ .string = content };
    return null;
}

fn plain_string_content(context: *const Context, range: TokenRange) ?[]const u8 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_only(context, range) orelse return null;
    if (inner.start + 1 != inner.end) return null;

    const token = context.tokens[inner.start];
    if (token.kind != .string) return null;

    const raw = context.text(token);
    if (raw.len < 2) return null;

    const quote = raw[0];

    if (quote != '"') {
        if (quote != '\'') return null;
    }

    if (raw[raw.len - 1] != quote) return null;

    const triple = raw.len >= 6 and raw[1] == quote and raw[2] == quote and
        raw[raw.len - 2] == quote and raw[raw.len - 3] == quote;
    const width: usize = if (triple) 3 else 1;
    const content = raw[width .. raw.len - width];

    if (std.mem.findScalar(u8, content, '\\') != null) return null;
    return content;
}

fn is_valid_json(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var cursor = skip_json_ws(text, 0);
    if (cursor >= text.len) return false;

    const end = parse_json_value(text, cursor) orelse return false;
    cursor = skip_json_ws(text, end);

    return cursor == text.len;
}

fn skip_json_ws(text: []const u8, start: usize) usize {
    assert(start <= text.len);

    var cursor = start;

    for (text[start..]) |byte| {
        const filled = byte != ' ' and byte != '\t' and byte != '\n' and byte != '\r';
        if (filled) break;

        cursor += 1;
    }

    assert(cursor >= start);
    assert(cursor <= text.len);

    return cursor;
}

fn parse_json_value(text: []const u8, start: usize) ?usize {
    assert(start < text.len);

    const State = enum(u8) { array_first, array_next, object_first, object_key, object_next };
    var stack: [json_stack_max]State = undefined;
    var depth: u32 = 0;
    var cursor = start;

    for (0..text.len + 1) |_| {
        cursor = skip_json_ws(text, cursor);
        if (cursor >= text.len) return null;

        if (text[cursor] == '{') {
            if (depth == json_stack_max) return null;

            stack[depth] = .object_first;
            depth += 1;
            cursor = skip_json_ws(text, cursor + 1);
            if (cursor >= text.len) return null;

            if (text[cursor] == '}') {
                depth -= 1;
                cursor += 1;
            } else {
                cursor = parse_json_object_key(text, cursor) orelse return null;
                stack[depth - 1] = .object_next;

                continue;
            }
        } else if (text[cursor] == '[') {
            if (depth == json_stack_max) return null;

            stack[depth] = .array_first;
            depth += 1;
            cursor = skip_json_ws(text, cursor + 1);
            if (cursor >= text.len) return null;

            if (text[cursor] == ']') {
                depth -= 1;
                cursor += 1;
            } else {
                stack[depth - 1] = .array_next;

                continue;
            }
        } else {
            cursor = parse_json_scalar(text, cursor) orelse return null;
        }

        const next = advance_json_containers(text, cursor, &stack, &depth) orelse return null;
        if (next.done) return next.cursor;

        cursor = next.cursor;
    }

    return null;
}

fn advance_json_containers(
    text: []const u8,
    start: usize,
    stack: anytype,
    depth: *u32,
) ?struct { cursor: u32, done: bool } {
    assert(start <= text.len);
    assert(depth.* <= json_stack_max);
    assert(stack.len == json_stack_max);

    var cursor = start;

    for (0..json_stack_max + 1) |_| {
        if (depth.* == 0) return .{ .cursor = @intCast(cursor), .done = true };

        cursor = skip_json_ws(text, cursor);
        if (cursor >= text.len) return null;

        const top = stack[depth.* - 1];

        if (top == .array_next) {
            if (text[cursor] == ']') {
                depth.* -= 1;
                cursor += 1;

                continue;
            }

            if (text[cursor] != ',') return null;
            return .{ .cursor = @intCast(cursor + 1), .done = false };
        }

        if (text[cursor] == '}') {
            depth.* -= 1;
            cursor += 1;

            continue;
        }

        if (text[cursor] != ',') return null;

        const after_key = parse_json_object_key(text, skip_json_ws(text, cursor + 1)) orelse
            return null;

        return .{ .cursor = @intCast(after_key), .done = false };
    }

    return null;
}

fn parse_json_object_key(text: []const u8, start: usize) ?usize {
    assert(start <= text.len);

    if (start >= text.len) return null;
    if (text[start] != '"') return null;

    const after_string = parse_json_string(text, start) orelse return null;
    const colon = skip_json_ws(text, after_string);
    if (colon >= text.len) return null;
    if (text[colon] != ':') return null;
    assert(colon > start);

    return colon + 1;
}

fn parse_json_string(text: []const u8, start: usize) ?usize {
    assert(start < text.len);
    assert(text[start] == '"');

    var cursor = start + 1;

    for (0..text.len - start) |_| {
        if (cursor >= text.len) return null;

        const byte = text[cursor];
        if (byte < 0x20) return null;

        if (byte == '"') {
            assert(cursor > start);

            return cursor + 1;
        }

        if (byte == '\\') {
            cursor += 2;
            if (cursor > text.len) return null;

            continue;
        }

        cursor += 1;
    }

    return null;
}

fn parse_json_scalar(text: []const u8, start: usize) ?usize {
    assert(start < text.len);

    if (text[start] == '"') return parse_json_string(text, start);

    const rest = text[start..];
    if (std.mem.startsWith(u8, rest, "true")) return start + 4;
    if (std.mem.startsWith(u8, rest, "false")) return start + 5;
    if (std.mem.startsWith(u8, rest, "null")) return start + 4;

    var cursor = start;
    if (text[cursor] == '-') cursor += 1;
    if (cursor >= text.len) return null;
    if (!std.ascii.isDigit(text[cursor])) return null;

    if (text[cursor] == '0') {
        cursor += 1;
    } else {
        for (text[cursor..]) |byte| {
            if (!std.ascii.isDigit(byte)) break;

            cursor += 1;
        }
    }

    if (cursor < text.len) {
        if (text[cursor] == '.') {
            cursor += 1;
            if (cursor >= text.len) return null;
            if (!std.ascii.isDigit(text[cursor])) return null;

            for (text[cursor..]) |byte| {
                if (!std.ascii.isDigit(byte)) break;

                cursor += 1;
            }
        }
    }

    if (cursor < text.len) {
        if (std.ascii.toLower(text[cursor]) == 'e') {
            cursor += 1;

            if (cursor < text.len) {
                switch (text[cursor]) {
                    '+', '-' => cursor += 1,
                    else => {},
                }
            }

            if (cursor >= text.len) return null;
            if (!std.ascii.isDigit(text[cursor])) return null;

            for (text[cursor..]) |byte| {
                if (!std.ascii.isDigit(byte)) break;

                cursor += 1;
            }
        }
    }

    assert(cursor > start);
    assert(cursor <= text.len);

    return cursor;
}

fn past_leading_arguments(
    context: *const Context,
    group: scylla.Brackets.Range,
    options: *const struct { helper: []const u8, start: u32 },
) ?u32 {
    assert(group.first < options.start);
    assert(group.last < context.tokens.len);

    var start = options.start;

    for (0..leading_arguments(context, options.helper)) |_| {
        const end = context.pairs.argument_end(start, group);
        if (end >= group.last) return null;

        start = end + 1;
    }

    assert(start >= options.start);

    return start;
}

fn leading_arguments(context: *const Context, helper: []const u8) u32 {
    assert(helper.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return 0;

    for (typed_helpers) |typed| {
        if (!std.mem.eql(u8, typed.name, helper)) continue;

        assert(typed.leading > 0);

        return typed.leading;
    }

    return 0;
}

fn argument_from(
    context: *const Context,
    group: scylla.Brackets.Range,
    start: u32,
) ?TokenRange {
    assert(start > group.first);
    assert(group.last < context.tokens.len);

    if (start >= group.last) return null;

    const end = context.pairs.argument_end(start, group);
    if (end <= start) return null;

    assert(end <= group.last);

    return .{ .end = end, .start = start };
}

fn range_text(context: *const Context, range: TokenRange) []const u8 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const span = stream.span_of_range(
        context.tokens,
        .{ .start = range.start, .until = range.end },
    );

    return scan.stripped_group(context.span_text(span));
}

fn passes_a_number_after(context: *const Context, index: u32, condition: TokenRange) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    if (opens_an_assert_statement(context, index)) return false;
    if (condition.end + 1 >= context.tokens.len) return false;
    if (!context.tokens[condition.end].is_punctuation(.comma)) return false;
    return context.tokens[condition.end + 1].kind == .number;
}

fn truth_of(context: *const Context, index: u32, condition: TokenRange) ?bool {
    assert(index < context.tokens.len);
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var stack: EvalStack = .{ .count = 0, .frames = undefined };
    var current: ?TokenRange = condition;
    var value: ?bool = null;

    for (0..eval_step_max) |_| {
        if (current) |range| {
            switch (eval_reduce(context, index, range, &stack)) {
                .eval => |next| current = next,
                .done => |resolved| {
                    current = null;
                    value = resolved;
                },
            }

            continue;
        }

        const frame = stack.pop() orelse return value;

        switch (eval_apply(context, frame, value, &stack)) {
            .eval => |next| current = next,
            .done => |resolved| value = resolved,
        }
    }

    return null;
}

fn eval_reduce(
    context: *const Context,
    index: u32,
    operand: TokenRange,
    stack: *EvalStack,
) EvalStep {
    assert(index < context.tokens.len);
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const inner = peel_parens_and_comptime(context, operand) orelse return .{ .done = null };
    if (is_a_generator(context, inner)) return .{ .done = true };

    if (context.front.language == .python) {
        if (context.tokens[inner.start].is_keyword(.lambda)) return .{ .done = true };

        if (split_python_conditional(context, inner)) |cond| {
            if (!stack.push(.{
                .conditional_cond = .{
                    .else_arm = cond.else_arm,
                    .then_arm = cond.then_arm,
                },
            })) return .{ .done = null };

            return .{ .eval = cond.condition };
        }
    }

    if (has_top_level_conditional(context, inner)) return .{ .done = null };

    if (split_top_level_or(context, inner)) |split| {
        return eval_reduce_disjunction(context, inner, split, stack);
    }

    if (split_top_level_and(context, inner)) |split| {
        return eval_reduce_conjunction(context, inner, split, stack);
    }

    if (peel_prefix_negation(context, inner)) |rest| {
        if (!stack.push(.negate)) return .{ .done = null };
        return .{ .eval = rest };
    }

    return .{ .done = leaf_truth(context, index, inner) };
}

fn eval_reduce_disjunction(
    context: *const Context,
    inner: TokenRange,
    split: u32,
    stack: *EvalStack,
) EvalStep {
    assert(split >= inner.start);
    assert(split < inner.end);

    const left = trim_significant(context, .{ .end = split, .start = inner.start }) orelse
        return .{ .done = null };
    const rest = trim_significant(context, .{ .end = inner.end, .start = split + 1 }) orelse
        return .{ .done = null };

    if (!stack.push(.{ .disjunction = .{ .all_false = true, .rest = rest } })) {
        return .{ .done = null };
    }

    return .{ .eval = left };
}

fn eval_reduce_conjunction(
    context: *const Context,
    inner: TokenRange,
    split: u32,
    stack: *EvalStack,
) EvalStep {
    assert(split >= inner.start);
    assert(split < inner.end);

    const left = trim_significant(context, .{ .end = split, .start = inner.start }) orelse
        return .{ .done = null };
    const rhs_start = conjunction_rhs_start(context, .{ .end = inner.end, .split = split });
    const rest = trim_significant(context, .{ .end = inner.end, .start = rhs_start }) orelse
        return .{ .done = null };

    if (!stack.push(.{ .conjunction = .{ .all_true = true, .rest = rest } })) {
        return .{ .done = null };
    }

    return .{ .eval = left };
}

fn eval_apply(
    context: *const Context,
    frame: EvalFrame,
    value: ?bool,
    stack: *EvalStack,
) EvalStep {
    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(frame.valid(@intCast(context.tokens.len)));
    assert(stack.count <= eval_depth_max);

    switch (frame) {
        .negate => return .{ .done = if (value) |truth| !truth else null },
        .conditional_cond => |arms| {
            if (value) |truth| return .{ .eval = if (truth) arms.then_arm else arms.else_arm };

            if (!stack.push(.{ .conditional_then = .{ .else_arm = arms.else_arm } })) {
                return .{ .done = null };
            }

            return .{ .eval = arms.then_arm };
        },
        .conditional_then => |arm| {
            const expected = value orelse return .{ .done = null };

            if (!stack.push(.{ .conditional_else = .{ .expected = expected } })) {
                return .{ .done = null };
            }

            return .{ .eval = arm.else_arm };
        },
        .conditional_else => |arm| {
            const actual = value orelse return .{ .done = null };

            return .{ .done = if (actual == arm.expected) actual else null };
        },
        .disjunction => |state| return eval_apply_disjunction(context, state, value, stack),
        .conjunction => |state| return eval_apply_conjunction(context, state, value, stack),
    }
}

fn eval_apply_disjunction(
    context: *const Context,
    state: @FieldType(EvalFrame, "disjunction"),
    value: ?bool,
    stack: *EvalStack,
) EvalStep {
    assert(state.rest.start <= state.rest.end);
    assert(state.rest.end <= context.tokens.len);

    if (value == true) return .{ .done = true };

    const all_false = state.all_false and value == false;
    if (state.rest.start == state.rest.end) return .{ .done = if (all_false) false else null };

    if (split_top_level_or(context, state.rest)) |split| {
        const next = trim_significant(context, .{
            .end = split,
            .start = state.rest.start,
        }) orelse return .{ .done = null };

        const rest = trim_significant(context, .{
            .end = state.rest.end,
            .start = split + 1,
        }) orelse return .{ .done = null };

        if (!stack.push(.{ .disjunction = .{ .all_false = all_false, .rest = rest } })) {
            return .{ .done = null };
        }

        return .{ .eval = next };
    }

    const empty: TokenRange = .{ .end = 0, .start = 0 };

    if (!stack.push(.{ .disjunction = .{ .all_false = all_false, .rest = empty } })) {
        return .{ .done = null };
    }

    return .{ .eval = state.rest };
}

fn eval_apply_conjunction(
    context: *const Context,
    state: @FieldType(EvalFrame, "conjunction"),
    value: ?bool,
    stack: *EvalStack,
) EvalStep {
    assert(state.rest.start <= state.rest.end);
    assert(state.rest.end <= context.tokens.len);

    if (value == false) return .{ .done = false };

    const all_true = state.all_true and value == true;
    if (state.rest.start == state.rest.end) return .{ .done = if (all_true) true else null };

    if (split_top_level_and(context, state.rest)) |split| {
        const next = trim_significant(context, .{
            .end = split,
            .start = state.rest.start,
        }) orelse return .{ .done = null };

        const rhs_start = conjunction_rhs_start(context, .{
            .end = state.rest.end,
            .split = split,
        });

        const rest = trim_significant(context, .{
            .end = state.rest.end,
            .start = rhs_start,
        }) orelse return .{ .done = null };

        if (!stack.push(.{ .conjunction = .{ .all_true = all_true, .rest = rest } })) {
            return .{ .done = null };
        }

        return .{ .eval = next };
    }

    const empty: TokenRange = .{ .end = 0, .start = 0 };

    if (!stack.push(.{ .conjunction = .{ .all_true = all_true, .rest = empty } })) {
        return .{ .done = null };
    }

    return .{ .eval = state.rest };
}

fn conjunction_rhs_start(context: *const Context, bounds: struct { end: u32, split: u32 }) u32 {
    assert(bounds.split < bounds.end);
    assert(bounds.end <= context.tokens.len);

    const next = bounds.split + 1;

    assert(next <= bounds.end);

    if (next >= bounds.end) return next;
    if (context.tokens[bounds.split].length != 1) return next;
    if (!context.tokens[next].is_punctuation(.ampersand_double)) return next;
    if (context.tokens[bounds.split].end() != context.tokens[next].offset) return next;
    return next + 1;
}

fn peel_parens_and_comptime(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var current = trim_significant(context, range) orelse return null;

    for (0..wrap_depth_max) |_| {
        if (is_a_generator(context, current)) break;

        if (is_zig_comptime(context, context.tokens[current.start])) {
            if (current.start + 1 >= current.end) return null;

            current = trim_significant(context, .{
                .end = current.end,
                .start = current.start + 1,
            }) orelse return null;

            continue;
        }

        if (support.peel_assertion_wrapper(context, current)) |inner| {
            current = trim_significant(context, inner) orelse return null;

            continue;
        }

        const inner = parenthesised_operand(context, current) orelse break;
        current = trim_significant(context, inner) orelse return null;
    }

    assert(current.start < current.end);
    assert(current.end <= range.end);

    return current;
}

fn is_zig_comptime(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return false;
    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), comptime_word);
}

fn peel_prefix_negation(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (!context.tokens[range.start].is_punctuation(.bang)) return null;
    if (range.start + 1 >= range.end) return null;

    const rest = trim_significant(context, .{
        .end = range.end,
        .start = range.start + 1,
    }) orelse return null;

    if (context.front.language != .python) {
        if (single_comparison(context, rest) != null) return null;
    }

    return rest;
}

fn split_python_conditional(context: *const Context, range: TokenRange) ?Conditional {
    assert(context.front.language == .python);
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var if_index: ?u32 = null;
    var else_index: ?u32 = null;
    var nested_if: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.is_keyword(.branch)) {
            if (if_index == null) {
                if_index = @intCast(cursor);
            } else {
                nested_if += 1;
            }

            continue;
        }

        if (!token.is_keyword(.branch_else)) continue;
        if (if_index == null) return null;

        if (nested_if == 0) {
            else_index = @intCast(cursor);

            break;
        }

        nested_if -= 1;
    }

    const if_at = if_index orelse return null;
    const else_at = else_index orelse return null;

    const then_arm = trim_significant(context, .{ .end = if_at, .start = range.start }) orelse
        return null;
    const condition = trim_significant(context, .{ .end = else_at, .start = if_at + 1 }) orelse
        return null;
    const else_arm = trim_significant(context, .{ .end = range.end, .start = else_at + 1 }) orelse
        return null;

    return .{ .condition = condition, .else_arm = else_arm, .then_arm = then_arm };
}

fn split_top_level_or(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.bar_double)) continue;

        const at: u32 = @intCast(cursor);

        assert(at >= range.start);
        assert(at < range.end);

        return at;
    }

    return null;
}

fn split_top_level_and(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.ampersand_double)) continue;

        const at: u32 = @intCast(cursor);
        if (opens_an_operand(context, at)) continue;

        assert(at >= range.start);
        assert(at < range.end);

        return at;
    }

    return null;
}

fn trim_significant(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const start = stream.significant_next(
        context.tokens,
        .{ .from = range.start, .until = range.end },
    ) orelse return null;

    var end = range.end;

    for (0..range.end - start) |_| {
        if (Token.is_significant(context.tokens[end - 1].kind)) break;

        end -= 1;
    }

    if (start >= end) return null;

    return .{ .end = end, .start = start };
}

fn has_top_level_conditional(context: *const Context, operand: TokenRange) bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[operand.start..operand.end]) |token| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_keyword(.branch)) return true;

        switch (context.front.language) {
            .javascript, .typescript => {
                if (std.mem.eql(u8, context.text(token), "?")) return true;
            },
            else => {},
        }
    }

    return false;
}

fn opens_an_operand(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var first = index;

    if (index > 0) {
        const adjacent = context.tokens[index - 1];

        if (adjacent.is_punctuation(.ampersand_double)) {
            if (adjacent.end() == context.tokens[index].offset) first = index - 1;
        }
    }

    const before = context.significant_before(first) orelse return true;
    const previous = context.tokens[before];

    if (previous.kind != .punctuation) return false;
    if (previous.is_punctuation(.ampersand_double)) return true;
    return scan.word_in(&operand_openers, context.text(previous));
}

fn leaf_truth(context: *const Context, index: u32, inner: TokenRange) ?bool {
    assert(index < context.tokens.len);
    assert(inner.start < inner.end);
    assert(inner.end <= context.tokens.len);

    if (constant_truth(context, inner)) |truth| return truth;

    if (single_comparison(context, inner)) |comparison| {
        if (literal_comparison_truth(context, comparison)) |truth| return truth;
        if (type_bound_truth(context, index, comparison)) |truth| return truth;
    }

    return chained_literal_comparison_truth(context, inner);
}

fn single_comparison(context: *const Context, operand: TokenRange) ?Comparison {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    var depth: u32 = 0;
    var found_at: ?u32 = null;
    var found_op: CompareOp = .equal;

    for (context.tokens[operand.start..operand.end], operand.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.is_punctuation(.ampersand_double)) return null;
        if (token.is_punctuation(.bar_double)) return null;

        const operator = compare_op_of(token) orelse {
            if (is_python_comparison_word(context, token)) return null;

            continue;
        };

        if (found_at != null) return null;

        found_at = @intCast(cursor);
        found_op = operator;
    }

    const at = found_at orelse return null;
    const left = trim_significant(context, .{ .end = at, .start = operand.start }) orelse
        return null;
    const right = trim_significant(context, .{ .end = operand.end, .start = at + 1 }) orelse
        return null;

    return .{ .left = left, .operator = found_op, .right = right };
}

fn compare_op_of(token: Token) ?CompareOp {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.kind != .punctuation) return null;

    return switch (token.kind.punctuation) {
        .equal => .equal,
        .greater => .greater,
        .greater_equal => .greater_equal,
        .less => .less,
        .less_equal => .less_equal,
        .not_equal => .not_equal,
        else => null,
    };
}

fn is_python_comparison_word(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .python) return false;
    if (!token.is_keyword(.other)) return false;

    const text = context.text(token);
    if (std.mem.eql(u8, text, "in")) return true;
    return std.mem.eql(u8, text, "is");
}

fn literal_comparison_truth(context: *const Context, comparison: Comparison) ?bool {
    assert(comparison.left.start < comparison.left.end);
    assert(comparison.right.start < comparison.right.end);

    const left = parse_literal_int(context, comparison.left) orelse return null;
    const right = parse_literal_int(context, comparison.right) orelse return null;

    return compare_ints(comparison.operator, &.{ .left = left, .right = right });
}

fn chained_literal_comparison_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    if (context.front.language != .python) return null;

    var depth: u32 = 0;
    var segment_start = operand.start;
    var value_previous: ?i128 = null;
    var op_previous: CompareOp = .equal;
    var op_count: u32 = 0;
    var all_hold = true;

    for (context.tokens[operand.start..operand.end], operand.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.ampersand_double)) return null;
        if (token.is_punctuation(.bar_double)) return null;

        const operator = compare_op_of(token) orelse {
            if (is_python_comparison_word(context, token)) return null;

            continue;
        };

        const part_end: u32 = @intCast(cursor);
        const part = trim_significant(context, .{ .end = part_end, .start = segment_start }) orelse
            return null;
        const value = parse_literal_int(context, part) orelse return null;

        if (value_previous) |left| {
            if (!compare_ints(op_previous, &.{ .left = left, .right = value })) all_hold = false;
        }

        value_previous = value;
        op_previous = operator;
        op_count += 1;
        segment_start = part_end + 1;
    }

    if (op_count < 2) return null;

    const tail = trim_significant(context, .{ .end = operand.end, .start = segment_start }) orelse
        return null;
    const value_last = parse_literal_int(context, tail) orelse return null;
    const left = value_previous orelse return null;

    if (!compare_ints(op_previous, &.{ .left = left, .right = value_last })) all_hold = false;

    return all_hold;
}

fn compare_ints(
    operator: CompareOp,
    values: *const struct { left: i128, right: i128 },
) bool {
    return switch (operator) {
        .equal => values.left == values.right,
        .greater => values.left > values.right,
        .greater_equal => values.left >= values.right,
        .less => values.left < values.right,
        .less_equal => values.left <= values.right,
        .not_equal => values.left != values.right,
    };
}

fn parse_literal_int(context: *const Context, range: TokenRange) ?i128 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (context.front.language == .python) return parse_python_unary_int(context, range);
    return parse_signed_int(context, range);
}

fn parse_python_unary_int(context: *const Context, range: TokenRange) ?i128 {
    assert(context.front.language == .python);
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var operations: [wrap_depth_max]UnaryOp = undefined;
    var op_count: u32 = 0;
    var current = trim_significant(context, range) orelse return null;

    for (0..wrap_depth_max) |_| {
        if (parenthesised_operand(context, current)) |inner| {
            current = trim_significant(context, inner) orelse return null;

            continue;
        }

        const operator = python_unary_op(context, context.tokens[current.start]) orelse break;
        if (current.start + 1 >= current.end) return null;
        if (op_count == wrap_depth_max) return null;

        operations[op_count] = operator;
        op_count += 1;
        current = trim_significant(context, .{
            .end = current.end,
            .start = current.start + 1,
        }) orelse return null;
    }

    if (current.start + 1 != current.end) return null;

    var value = python_int_atom(context, context.tokens[current.start], op_count > 0) orelse
        return null;
    var step = op_count;

    for (0..op_count) |_| {
        step -= 1;

        value = switch (operations[step]) {
            .bit_not => std.math.sub(i128, -1, value) catch |err| switch (err) {
                error.Overflow => return null,
            },
            .minus => std.math.sub(i128, 0, value) catch |err| switch (err) {
                error.Overflow => return null,
            },
            .plus => value,
        };
    }

    return value;
}

fn python_unary_op(context: *const Context, token: Token) ?UnaryOp {
    assert(token.end() <= context.source.len);
    assert(context.front.language == .python);

    if (token.kind != .punctuation) return null;

    const text = context.text(token);
    if (std.mem.eql(u8, text, "~")) return .bit_not;
    if (std.mem.eql(u8, text, "-")) return .minus;
    if (std.mem.eql(u8, text, "+")) return .plus;
    return null;
}

fn python_int_atom(context: *const Context, token: Token, allow_bool: bool) ?i128 {
    assert(token.end() <= context.source.len);
    assert(context.front.language == .python);

    const text = context.text(token);

    if (token.kind == .number) {
        const magnitude = parse_unsigned_int_text(text) orelse return null;

        return std.math.cast(i128, magnitude);
    }

    if (!allow_bool) return null;
    if (std.mem.eql(u8, text, "True")) return 1;
    if (std.mem.eql(u8, text, "False")) return 0;
    return null;
}

fn parse_signed_int(context: *const Context, range: TokenRange) ?i128 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_only(context, range) orelse return null;
    var negative = false;
    var number_index = inner.start;

    if (inner.start + 2 == inner.end) {
        const sign = context.text(context.tokens[inner.start]);
        if (std.mem.eql(u8, sign, "-")) {
            negative = true;
        } else if (std.mem.eql(u8, sign, "+")) {
            negative = false;
        } else {
            return null;
        }

        number_index = inner.start + 1;
    } else {
        if (inner.start + 1 != inner.end) return null;
    }

    const token = context.tokens[number_index];
    if (token.kind != .number) return null;

    const magnitude = parse_unsigned_int_text(context.text(token)) orelse return null;
    const value: i128 = std.math.cast(i128, magnitude) orelse return null;

    assert(value >= 0);

    if (negative) {
        const negated = -value;

        assert(negated <= 0);

        return negated;
    }

    return value;
}

fn parse_unsigned_int_text(text: []const u8) ?u128 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return null;

    var radix: u8 = 10;
    var digits = strip_rust_int_suffix(text);

    if (prefixes_a_radix(digits)) {
        radix = switch (digits[1]) {
            'b', 'B' => 2,
            'o', 'O' => 8,
            'x', 'X' => 16,
            else => return null,
        };
        digits = digits[2..];
    }

    if (digits.len == 0) return null;

    var total: u128 = 0;
    var seen_digit = false;

    for (digits) |byte| {
        if (byte == '_') continue;

        const digit = std.fmt.charToDigit(byte, radix) catch |err| switch (err) {
            error.InvalidCharacter => return null,
        };

        const shifted = std.math.mul(u128, total, radix) catch |err| switch (err) {
            error.Overflow => return null,
        };

        total = std.math.add(u128, shifted, digit) catch |err| switch (err) {
            error.Overflow => return null,
        };

        seen_digit = true;
    }

    if (!seen_digit) return null;
    return total;
}

fn strip_rust_int_suffix(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const suffixes = [_][]const u8{
        "i128",
        "i16",
        "i32",
        "i64",
        "i8",
        "isize",
        "u128",
        "u16",
        "u32",
        "u64",
        "u8",
        "usize",
    };

    for (suffixes) |suffix| {
        if (text.len <= suffix.len) continue;
        if (!std.mem.endsWith(u8, text, suffix)) continue;

        const base = std.mem.trimEnd(u8, text[0 .. text.len - suffix.len], "_");
        if (base.len > 0) return base;
    }

    return text;
}

fn peel_parens_only(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var current = trim_significant(context, range) orelse return null;

    for (0..wrap_depth_max) |_| {
        const inner = parenthesised_operand(context, current) orelse break;
        current = trim_significant(context, inner) orelse return null;
    }

    return current;
}

fn type_bound_truth(context: *const Context, index: u32, comparison: Comparison) ?bool {
    assert(index < context.tokens.len);
    assert(comparison.left.start < comparison.left.end);

    switch (comparison.operator) {
        .equal, .not_equal => return null,
        .greater, .greater_equal, .less, .less_equal => {},
    }

    return switch (context.front.language) {
        .python => python_length_bound_truth(context, comparison),
        .zig => typed_bound_truth(context, index, comparison),
        .rust => typed_bound_truth(context, index, comparison),
        .go => typed_bound_truth(context, index, comparison),
        .odin => typed_bound_truth(context, index, comparison),
        else => null,
    };
}

fn typed_bound_truth(context: *const Context, index: u32, comparison: Comparison) ?bool {
    assert(index < context.tokens.len);
    assert(comparison.left.start < comparison.left.end);

    if (operand_int_type_of(context, index, comparison.left)) |left_type| {
        return int_bound_holds(context, &left_type, comparison.operator, comparison.right);
    }

    if (operand_int_type_of(context, index, comparison.right)) |right_type| {
        return int_bound_holds(context, &right_type, comparison.operator.flip(), comparison.left);
    }

    return null;
}

fn operand_int_type_of(context: *const Context, index: u32, range: TokenRange) ?IntType {
    assert(index < context.tokens.len);
    assert(range.start < range.end);

    return switch (context.front.language) {
        .zig => zig_int_type_of(context, index, range),
        .rust => rust_int_type_of(context, index, range),
        .go => go_int_type_of(context, index, range),
        .odin => odin_int_type_of(context, index, range),
        else => null,
    };
}

fn int_bound_holds(
    context: *const Context,
    left_type: *const IntType,
    operator: CompareOp,
    right: TokenRange,
) ?bool {
    assert(left_type.name.len > 0);
    assert(right.start < right.end);
    assert(operator != .equal);
    assert(operator != .not_equal);

    if (parse_signed_int(context, right)) |value| {
        return zig_type_vs_int(left_type, operator, value);
    }

    const bound = switch (context.front.language) {
        .zig => parse_math_bound(context, right),
        .rust => parse_rust_math_bound(context, right),
        .go => parse_go_math_bound(context, right),
        .odin => parse_odin_math_bound(context, right),
        else => null,
    } orelse return null;

    return zig_type_vs_math_bound(left_type, operator, &bound);
}

fn declared_int_type(context: *const Context, operand: *const Operand) ?IntType {
    assert(operand.assertion < context.tokens.len);
    assert(operand.name < context.tokens.len);

    const binding = binding_of_operand(context, operand) orelse return null;
    const declared_at = context.front.bindings().at(binding).name.offset;
    if (context.function_at(declared_at) == null) return null;
    return binding_int_type(context, binding);
}

fn binding_of_operand(context: *const Context, operand: *const Operand) ?u32 {
    assert(operand.assertion < context.tokens.len);
    assert(operand.name < context.tokens.len);

    const name = context.tokens[operand.name];
    if (name.kind != .identifier) return null;
    if (binding_at(context, operand.name)) |binding| return binding;
    if (context.front.language != .rust) return null;

    return rust_types.binding_in_macro(
        context,
        &.{ .macro = operand.assertion, .name = name.span() },
    );
}

fn binding_at(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(context.tokens[index].span()) orelse return null;

    return bindings.reference_at(found).resolution.bound;
}

fn names_a_binding(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.tokens[index].kind != .identifier) return false;
    return binding_at(context, index) != null;
}

fn binding_int_type(context: *const Context, binding: u32) ?IntType {
    assert(binding < context.front.bindings().count());

    switch (context.front.language) {
        .go => return parse_go_int_type(type_word_of(context, binding) orelse return null),
        .odin => {
            const spelled = odin_types.declared_type(context, binding) orelse return null;
            const name = odin_types.primitive_name(context, spelled) orelse return null;

            return parse_odin_int_type(name);
        },
        .rust => {
            const spelled = rust_types.declared_type(context, binding) orelse return null;
            const name = rust_types.primitive_name(context, spelled) orelse return null;

            return parse_rust_int_type(name);
        },
        .zig => return parse_zig_int_type(type_word_of(context, binding) orelse return null),
        else => return null,
    }
}

fn type_word_of(context: *const Context, binding: u32) ?[]const u8 {
    assert(context.front.language == .go or context.front.language == .zig);
    assert(binding < context.front.bindings().count());

    const start = type_start_of(context, binding) orelse return null;
    if (context.tokens[start].kind != .identifier) return null;
    if (names_a_binding(context, start)) return null;
    return context.text(context.tokens[start]);
}

fn type_start_of(context: *const Context, binding: u32) ?u32 {
    const bindings = context.front.bindings();

    assert(context.front.language == .go or context.front.language == .zig);
    assert(binding < bindings.count());

    const name = context.lexer_index_at(bindings.at(binding).name.offset) orelse return null;
    var cursor = token_after(context, name) orelse return null;

    if (context.front.language == .zig) {
        if (!context.tokens[cursor].is_punctuation(.colon)) return null;
        return token_after(context, cursor);
    }

    for (0..names_per_type_max) |_| {
        if (!context.tokens[cursor].is_punctuation(.comma)) return cursor;

        const sibling = token_after(context, cursor) orelse return null;
        if (context.tokens[sibling].kind != .identifier) return null;

        cursor = token_after(context, sibling) orelse return null;
    }

    return null;
}

fn token_after(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return next_significant_index(context.tokens, .{
        .start = index + 1,
        .stop = @intCast(context.tokens.len),
    });
}

fn type_of_length(context: *const Context, index: u32, receiver: TokenRange) ?IntType {
    assert(index < context.tokens.len);
    assert(receiver.start < receiver.end);

    const counted: IntType = .{ .bits = null, .name = "usize", .signed = false };
    const lengths = declared_lengths(context);
    if (lengths == .word) return counted;

    if (receiver.start + 1 == receiver.end) {
        const operand: Operand = .{ .assertion = index, .name = receiver.start };
        if (holds_a_counted_type(context, &operand)) return counted;
    }

    if (lengths == .other) return null;
    return .{ .bits = null, .name = counting_word, .signed = false };
}

fn declared_lengths(context: *const Context) Lengths {
    assert(context.front.language == .rust or context.front.language == .zig);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_named(counting_word);
    var found: Lengths = .word;

    for (0..namesake_count_max) |_| {
        const binding = candidates.next() orelse return found;

        assert(binding < bindings.count());

        if (!std.mem.eql(u8, context.span_text(bindings.at(binding).name), counting_word)) continue;
        if (!is_read_through_a_receiver(context, binding)) continue;

        const held = member_int_type(context, binding) orelse return .other;
        if (held.signed) return .other;
        if (!std.mem.eql(u8, held.name, "usize")) found = .unsigned;
    }

    return .other;
}

fn is_read_through_a_receiver(context: *const Context, binding: u32) bool {
    assert(context.front.language == .rust or context.front.language == .zig);
    assert(binding < context.front.bindings().count());

    const held = context.front.bindings().at(binding);

    return switch (held.class) {
        .constant, .field, .other => context.function_at(held.name.offset) == null,
        .function, .import, .local, .parameter, .type, .variant => false,
        .method => context.front.language == .rust,
    };
}

fn member_int_type(context: *const Context, binding: u32) ?IntType {
    assert(context.front.language == .rust or context.front.language == .zig);
    assert(binding < context.front.bindings().count());

    if (context.front.language == .zig) return binding_int_type(context, binding);
    return parse_rust_int_type(rust_types.binding_returned_name(context, binding) orelse
        return null);
}

fn holds_a_counted_type(context: *const Context, operand: *const Operand) bool {
    assert(context.front.language == .rust or context.front.language == .zig);
    assert(operand.name < context.tokens.len);

    const binding = binding_of_operand(context, operand) orelse return false;

    if (context.front.language == .zig) {
        const start = type_start_of(context, binding) orelse return false;

        return context.tokens[start].is_punctuation(.bracket_open);
    }

    const spelled = rust_types.declared_type(context, binding) orelse return false;
    const held = rust_types.pointee(context, spelled);

    return switch (held.kind()) {
        .type_array, .type_slice => true,
        else => rust_types.names_a_type_of(context, held, &rust_counted_types),
    };
}

fn rust_int_type_of(context: *const Context, index: u32, range: TokenRange) ?IntType {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;

    if (is_rust_length_call(context, inner)) {
        return type_of_length(context, index, .{ .end = inner.end - 4, .start = inner.start });
    }

    if (inner.start + 1 != inner.end) return null;
    return declared_int_type(context, &.{ .assertion = index, .name = inner.start });
}

fn is_rust_length_call(context: *const Context, range: TokenRange) bool {
    assert(context.front.language == .rust);
    assert(range.start < range.end);

    if (range.end - range.start < 5) return false;
    if (!context.tokens[range.end - 1].is_punctuation(.paren_close)) return false;
    if (!context.tokens[range.end - 2].is_punctuation(.paren_open)) return false;

    const method = context.tokens[range.end - 3];
    if (method.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(method), counting_word)) return false;
    if (!context.tokens[range.end - 4].is_punctuation(.dot)) return false;
    return true;
}

fn parse_rust_int_type(text: []const u8) ?IntType {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "usize")) return .{ .bits = null, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "isize")) return .{ .bits = null, .name = text, .signed = true };

    const signed = if (std.mem.startsWith(u8, text, "i"))
        true
    else if (std.mem.startsWith(u8, text, "u"))
        false
    else
        return null;

    const bits: u16 = for (rust_int_widths) |width| {
        if (std.mem.eql(u8, text[1..], width.digits)) break width.bits;
    } else return null;

    return .{ .bits = bits, .name = text, .signed = signed };
}

fn parse_rust_math_bound(context: *const Context, range: TokenRange) ?MathBound {
    assert(context.front.language == .rust);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;
    const tokens = context.tokens;
    if (inner.end - inner.start < 3) return null;

    const last = tokens[inner.end - 1];
    if (last.kind != .identifier) return null;

    const bound_text = context.text(last);
    const kind: @FieldType(MathBound, "kind") = if (std.mem.eql(u8, bound_text, "MAX"))
        .max
    else if (std.mem.eql(u8, bound_text, "MIN"))
        .min
    else
        return null;

    const separator = tokens[inner.end - 2];
    if (!separator.is_punctuation(.colon)) return null;
    if (!context.is_path_separator(separator)) return null;

    const type_token = tokens[inner.end - 3];
    if (type_token.kind != .identifier) return null;

    const int_type = parse_rust_int_type(context.text(type_token)) orelse return null;

    return .{ .int_type = int_type, .kind = kind };
}

fn go_int_type_of(context: *const Context, index: u32, range: TokenRange) ?IntType {
    assert(context.front.language == .go);
    assert(index < context.tokens.len);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;

    if (is_length_or_cap_call(context, inner)) {
        return .{ .bits = null, .name = counting_word, .signed = false };
    }

    if (inner.start + 1 != inner.end) return null;
    return declared_int_type(context, &.{ .assertion = index, .name = inner.start });
}

fn is_length_or_cap_call(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.start + 2 >= range.end) return false;

    const first = context.tokens[range.start];
    if (first.kind != .identifier) return false;

    const name = context.text(first);

    if (!std.mem.eql(u8, name, counting_word)) {
        if (!std.mem.eql(u8, name, "cap")) return false;
    }

    if (names_a_binding(context, range.start)) return false;
    if (!context.tokens[range.start + 1].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(range.start + 1) orelse return false;

    return close == range.end - 1;
}

fn parse_go_int_type(text: []const u8) ?IntType {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "uint")) return .{ .bits = null, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "uintptr")) return .{ .bits = null, .name = text, .signed = false };

    if (std.mem.eql(u8, text, "int")) return .{ .bits = null, .name = text, .signed = true };
    if (std.mem.eql(u8, text, "uint8")) return .{ .bits = 8, .name = "uint8", .signed = false };
    if (std.mem.eql(u8, text, "byte")) return .{ .bits = 8, .name = "uint8", .signed = false };

    if (std.mem.eql(u8, text, "uint16")) return .{ .bits = 16, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "uint32")) return .{ .bits = 32, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "uint64")) return .{ .bits = 64, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "int8")) return .{ .bits = 8, .name = text, .signed = true };
    if (std.mem.eql(u8, text, "int16")) return .{ .bits = 16, .name = text, .signed = true };
    if (std.mem.eql(u8, text, "int32")) return .{ .bits = 32, .name = "int32", .signed = true };
    if (std.mem.eql(u8, text, "rune")) return .{ .bits = 32, .name = "int32", .signed = true };

    if (std.mem.eql(u8, text, "int64")) return .{ .bits = 64, .name = text, .signed = true };
    return null;
}

fn parse_go_math_bound(context: *const Context, range: TokenRange) ?MathBound {
    assert(context.front.language == .go);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;
    const tokens = context.tokens;
    if (inner.end - inner.start != 3) return null;
    if (!names_go_math(context, inner.start)) return null;
    if (!tokens[inner.start + 1].is_punctuation(.dot)) return null;

    const name = context.text(tokens[inner.start + 2]);
    const kind: @FieldType(MathBound, "kind") = if (std.mem.startsWith(u8, name, "Max"))
        .max
    else if (std.mem.startsWith(u8, name, "Min"))
        .min
    else
        return null;

    const rest = name[3..];
    var lower_buffer: [16]u8 = undefined;
    if (rest.len == 0) return null;
    if (rest.len > lower_buffer.len) return null;

    for (rest, 0..) |byte, position| lower_buffer[position] = std.ascii.toLower(byte);

    const int_type = parse_go_int_type(lower_buffer[0..rest.len]) orelse return null;

    return .{ .int_type = int_type, .kind = kind };
}

fn names_go_math(context: *const Context, index: u32) bool {
    assert(context.front.language == .go);
    assert(index < context.tokens.len);

    if (context.tokens[index].kind != .identifier) return false;

    const binding = binding_at(context, index) orelse
        return std.mem.eql(u8, context.text(context.tokens[index]), "math");
    const held = context.front.bindings().at(binding);
    if (held.class != .import) return false;
    if (held.node >= context.front.node_count()) return false;

    const path = context.view(held.node).go.child_first_of(.basic_lit) orelse return false;

    return std.mem.eql(u8, context.span_text(path.span()), "\"math\"");
}

fn odin_int_type_of(context: *const Context, index: u32, range: TokenRange) ?IntType {
    assert(context.front.language == .odin);
    assert(index < context.tokens.len);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;

    if (is_length_or_cap_call(context, inner)) {
        return .{ .bits = null, .name = counting_word, .signed = false };
    }

    if (inner.start + 1 != inner.end) return null;
    return declared_int_type(context, &.{ .assertion = index, .name = inner.start });
}

fn parse_odin_int_type(text: []const u8) ?IntType {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "uint")) return .{ .bits = null, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "uintptr")) return .{ .bits = null, .name = text, .signed = false };

    if (std.mem.eql(u8, text, "int")) return .{ .bits = null, .name = text, .signed = true };
    if (std.mem.eql(u8, text, "byte")) return .{ .bits = 8, .name = "u8", .signed = false };

    const has_byte_order = std.mem.endsWith(u8, text, "le") or std.mem.endsWith(u8, text, "be");
    const base = if (has_byte_order)
        text[0 .. text.len - 2]
    else
        text;

    return parse_rust_int_type(base);
}

fn parse_odin_math_bound(context: *const Context, range: TokenRange) ?MathBound {
    assert(context.front.language == .odin);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;
    const tokens = context.tokens;
    if (inner.end - inner.start != 4) return null;
    if (names_a_binding(context, inner.start)) return null;

    const callee = context.text(tokens[inner.start]);
    const kind: @FieldType(MathBound, "kind") = if (std.mem.eql(u8, callee, "max"))
        .max
    else if (std.mem.eql(u8, callee, "min"))
        .min
    else
        return null;

    if (!tokens[inner.start + 1].is_punctuation(.paren_open)) return null;
    if (!tokens[inner.start + 3].is_punctuation(.paren_close)) return null;

    const int_type = parse_odin_int_type(context.text(tokens[inner.start + 2])) orelse return null;

    return .{ .int_type = int_type, .kind = kind };
}

fn python_length_bound_truth(context: *const Context, comparison: Comparison) ?bool {
    assert(context.front.language == .python);
    assert(comparison.left.start < comparison.left.end);

    if (is_python_length_call(context, comparison.left)) {
        const value = parse_signed_int(context, comparison.right) orelse return null;

        return non_negative_vs_int(comparison.operator, value);
    }

    if (is_python_length_call(context, comparison.right)) {
        const value = parse_signed_int(context, comparison.left) orelse return null;

        return non_negative_vs_int(comparison.operator.flip(), value);
    }

    return null;
}

fn is_python_length_call(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_only(context, range) orelse return false;
    if (inner.start + 2 >= inner.end) return false;

    const first = context.tokens[inner.start];
    if (first.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(first), counting_word)) return false;
    if (names_a_binding(context, inner.start)) return false;
    if (!context.tokens[inner.start + 1].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(inner.start + 1) orelse return false;

    return close == inner.end - 1;
}

fn non_negative_vs_int(operator: CompareOp, value: i128) ?bool {
    assert(operator != .equal);
    assert(operator != .not_equal);

    return switch (operator) {
        .greater_equal => if (value <= 0) true else null,
        .less => if (value <= 0) false else null,
        .greater => if (value < 0) true else null,
        .less_equal => if (value < 0) false else null,
        .equal, .not_equal => null,
    };
}

fn zig_int_type_of(context: *const Context, index: u32, range: TokenRange) ?IntType {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;

    if (is_zig_length_path(context, inner)) {
        return type_of_length(context, index, .{ .end = inner.end - 2, .start = inner.start });
    }

    if (inner.start + 1 != inner.end) return null;
    return declared_int_type(context, &.{ .assertion = index, .name = inner.start });
}

fn is_zig_length_path(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.end - range.start < 3) return false;

    const last = context.tokens[range.end - 1];
    if (last.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(last), counting_word)) return false;
    if (!context.tokens[range.end - 2].is_punctuation(.dot)) return false;

    var depth: u32 = 0;

    for (context.tokens[range.start .. range.end - 2]) |token| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .identifier) continue;
        if (token.is_punctuation(.dot)) continue;

        const text = context.text(token);
        if (std.mem.eql(u8, text, ".*")) continue;
        if (std.mem.eql(u8, text, ".?")) continue;
        return false;
    }

    return true;
}

fn parse_zig_int_type(text: []const u8) ?IntType {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "usize")) return .{ .bits = null, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "isize")) return .{ .bits = null, .name = text, .signed = true };
    if (text.len < 2) return null;

    const signed = switch (text[0]) {
        'i' => true,
        'u' => false,
        else => return null,
    };

    const bits = std.fmt.parseInt(u16, text[1..], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    if (bits == 0) return null;
    if (bits > 128) return null;

    return .{ .bits = bits, .name = text, .signed = signed };
}

fn zig_type_vs_int(int_type: *const IntType, operator: CompareOp, value: i128) ?bool {
    assert(int_type.name.len > 0);
    assert(operator != .equal);
    assert(operator != .not_equal);

    if (!int_type.signed) {
        if (non_negative_vs_int(operator, value)) |truth| return truth;
    }

    const bits = int_type.bits orelse return null;
    if (bits > 64) return null;

    const type_min: i128 = if (int_type.signed)
        -(@as(i128, 1) << @intCast(bits - 1))
    else
        0;

    const type_max: i128 = if (int_type.signed)
        (@as(i128, 1) << @intCast(bits - 1)) - 1
    else
        (@as(i128, 1) << @intCast(bits)) - 1;

    return switch (operator) {
        .greater_equal => if (value <= type_min) true else if (value > type_max) false else null,
        .less => if (value <= type_min) false else if (value > type_max) true else null,
        .greater => if (value < type_min) true else if (value >= type_max) false else null,
        .less_equal => if (value < type_min) false else if (value >= type_max) true else null,
        .equal, .not_equal => null,
    };
}

fn parse_math_bound(context: *const Context, range: TokenRange) ?MathBound {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_only(context, range) orelse return null;
    const tokens = context.tokens;

    if (inner.end - inner.start < 4) return null;

    var cursor = inner.start;

    if (tokens[cursor].kind == .identifier) {
        if (std.mem.eql(u8, context.text(tokens[cursor]), "std")) {
            if (cursor + 2 >= inner.end) return null;
            if (!tokens[cursor + 1].is_punctuation(.dot)) return null;

            cursor += 2;
        }
    }

    if (cursor + 5 >= inner.end) return null;
    if (tokens[cursor].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(tokens[cursor]), "math")) return null;
    if (!tokens[cursor + 1].is_punctuation(.dot)) return null;

    const name = context.text(tokens[cursor + 2]);
    const kind: @FieldType(MathBound, "kind") = if (std.mem.eql(u8, name, "maxInt"))
        .max
    else if (std.mem.eql(u8, name, "minInt"))
        .min
    else
        return null;

    if (!tokens[cursor + 3].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(cursor + 3) orelse return null;
    if (close != inner.end - 1) return null;

    const argument = trim_significant(context, .{ .end = close, .start = cursor + 4 }) orelse
        return null;
    if (argument.start + 1 != argument.end) return null;

    const int_type = parse_zig_int_type(context.text(tokens[argument.start])) orelse return null;

    return .{ .int_type = int_type, .kind = kind };
}

fn zig_type_vs_math_bound(
    left: *const IntType,
    operator: CompareOp,
    bound: *const MathBound,
) ?bool {
    assert(left.name.len > 0);
    assert(bound.int_type.name.len > 0);
    assert(operator != .equal);
    assert(operator != .not_equal);

    const target = &bound.int_type;

    switch (bound.kind) {
        .max => {
            const covers = zig_max_fits_in(.{ .left = left, .right = target });
            const strict = zig_max_strictly_below(.{ .left = left, .right = target });

            return switch (operator) {
                .less_equal => if (covers) true else null,
                .greater => if (covers) false else null,
                .less => if (strict) true else null,
                .greater_equal => if (strict) false else null,
                .equal, .not_equal => null,
            };
        },
        .min => {
            const covers = zig_min_at_least(.{ .left = left, .right = target });
            const strict = zig_min_strictly_above(.{ .left = left, .right = target });

            return switch (operator) {
                .greater_equal => if (covers) true else null,
                .less => if (covers) false else null,
                .greater => if (strict) true else null,
                .less_equal => if (strict) false else null,
                .equal, .not_equal => null,
            };
        },
    }
}

fn zig_max_fits_in(pair: struct { left: *const IntType, right: *const IntType }) bool {
    assert(pair.left.name.len > 0);
    assert(pair.right.name.len > 0);

    if (std.mem.eql(u8, pair.left.name, pair.right.name)) return true;

    const left_bits = pair.left.bits orelse return false;
    const right_bits = pair.right.bits orelse return false;

    if (pair.left.signed == pair.right.signed) return left_bits <= right_bits;
    if (pair.right.signed) return left_bits < right_bits;
    return left_bits <= right_bits + 1;
}

fn zig_max_strictly_below(pair: struct { left: *const IntType, right: *const IntType }) bool {
    assert(pair.left.name.len > 0);
    assert(pair.right.name.len > 0);

    const left_bits = pair.left.bits orelse return false;
    const right_bits = pair.right.bits orelse return false;

    if (pair.left.signed == pair.right.signed) return left_bits < right_bits;
    if (pair.right.signed) return left_bits + 1 < right_bits;
    return left_bits <= right_bits;
}

fn zig_min_at_least(pair: struct { left: *const IntType, right: *const IntType }) bool {
    assert(pair.left.name.len > 0);
    assert(pair.right.name.len > 0);

    if (std.mem.eql(u8, pair.left.name, pair.right.name)) return true;
    if (!pair.left.signed) return true;
    if (!pair.right.signed) return false;

    const left_bits = pair.left.bits orelse return false;
    const right_bits = pair.right.bits orelse return false;

    return left_bits <= right_bits;
}

fn zig_min_strictly_above(pair: struct { left: *const IntType, right: *const IntType }) bool {
    assert(pair.left.name.len > 0);
    assert(pair.right.name.len > 0);

    if (!pair.left.signed) return pair.right.signed;
    if (!pair.right.signed) return false;

    const left_bits = pair.left.bits orelse return false;
    const right_bits = pair.right.bits orelse return false;

    return left_bits < right_bits;
}

fn parenthesised_operand(context: *const Context, operand: TokenRange) ?TokenRange {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    if (operand.start + 2 >= operand.end) return null;
    if (!context.tokens[operand.start].is_punctuation(.paren_open)) return null;

    const partner = context.pairs.partner_of(operand.start) orelse return null;
    if (partner != operand.end - 1) return null;

    const inside: TokenRange = .{ .end = partner, .start = operand.start + 1 };
    if (control.top_level_punctuation(context, inside, .comma) != null) return null;
    return inside;
}

fn constant_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const first = context.tokens[operand.start];

    if (context.front.language != .python) {
        if (operand.start + 1 != operand.end) return null;

        const text = context.text(first);
        if (scan.word_in(&truths, text)) return true;
        if (scan.word_in(&falsehoods, text)) return false;
        return null;
    }

    if (first.kind == .string) return strings_truth(context, operand);
    if (first.is_keyword(.lambda)) return true;
    if (first.opens_a_group()) return display_truth(context, operand);
    if (operand.start + 1 == operand.end) return python_word_truth(context, first);
    if (signed_truth(context, operand)) |truth| return truth;
    if (parse_python_unary_int(context, operand)) |value| return value != 0;
    return null;
}

fn python_word_truth(context: *const Context, token: Token) ?bool {
    assert(context.front.language == .python);
    assert(token.end() <= context.source.len);

    const text = context.text(token);

    if (token.kind == .number) return number_truth(text);
    if (scan.word_in(&python_truths, text)) return true;
    if (scan.word_in(&python_falsehoods, text)) return false;
    return null;
}

fn signed_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    if (operand.start + 2 != operand.end) return null;
    if (!scan.word_in(&sign_words, context.text(context.tokens[operand.start]))) return null;

    const number = context.tokens[operand.start + 1];
    if (number.kind != .number) return null;
    return number_truth(context.text(number));
}

pub fn number_truth(text: []const u8) ?bool {
    assert(text.len <= std.math.maxInt(u32));

    const unsigned = std.mem.trimStart(u8, text, sign_bytes);
    const radix = prefixes_a_radix(unsigned);
    const digits = if (radix) unsigned[2..] else unsigned;

    for (digits) |byte| {
        if (byte == '0') continue;
        if (byte == '_') continue;
        if (byte == '.') continue;
        if (std.ascii.isDigit(byte)) return true;

        if (radix) {
            if (std.ascii.isHex(byte)) return true;
            return null;
        }

        if (std.mem.findScalar(u8, number_suffixes, byte) != null) return false;
        return null;
    }

    return false;
}

fn prefixes_a_radix(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len <= 2) return false;
    if (text[0] != '0') return false;
    return std.mem.findScalar(u8, radix_markers, text[1]) != null;
}

fn strings_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(context.front.language == .python);

    var fields: u32 = 0;
    var filled = false;
    var formatting = false;
    var raw = false;
    var replaced = false;

    for (context.tokens[operand.start..operand.end]) |token| {
        if (formatting) {
            const kind = token.exact_kind(PythonKind) orelse continue;

            switch (kind) {
                .brace_open => {
                    fields += 1;
                    replaced = true;
                },
                .brace_close => fields -|= 1,
                .f_string_end => formatting = fields > 0,
                .f_string_middle => {
                    const text = context.text(token);

                    if (fields == 0) filled = filled or support.holds_a_character(text, raw);
                },
                else => {},
            }

            continue;
        }

        if (token.kind != .string) return null;

        switch (piece_of(context, token) orelse return null) {
            .empty => {},
            .filled => filled = true,
            .opening => {
                formatting = true;
                raw = std.mem.findAny(u8, context.text(token), raw_prefixes) != null;
            },
            .template => return true,
        }
    }

    if (formatting) return null;
    if (filled) return true;
    if (replaced) return null;
    return false;
}

fn piece_of(context: *const Context, token: Token) ?Piece {
    assert(token.kind == .string);
    assert(token.end() <= context.source.len);

    const kind = token.exact_kind(PythonKind) orelse return null;
    const text = context.text(token);

    return switch (kind) {
        .f_string_start => opening_piece(text),
        .string_bytes, .string_plain => quoted_piece(text),
        else => null,
    };
}

fn opening_piece(text: []const u8) Piece {
    assert(text.len > 0);

    if (std.mem.findAny(u8, text, template_prefixes) != null) return .template;
    return .opening;
}

fn quoted_piece(text: []const u8) ?Piece {
    assert(text.len <= std.math.maxInt(u32));

    const quote = std.mem.findAny(u8, text, quote_bytes) orelse return null;
    const body = text[quote..];
    if (body.len < 2) return null;

    const raw = std.mem.findAny(u8, text[0..quote], raw_prefixes) != null;
    const width: usize = if (opens_a_triple_quote(body)) 3 else 1;

    assert(body.len >= 2 * width);

    if (support.holds_a_character(body[width .. body.len - width], raw)) return .filled;
    return .empty;
}

fn opens_a_triple_quote(body: []const u8) bool {
    assert(body.len >= 2);

    if (body.len < 6) return false;
    if (body[1] != body[0]) return false;
    return body[2] == body[0];
}

fn display_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(context.tokens[operand.start].opens_a_group());

    const partner = context.pairs.partner_of(operand.start) orelse return null;
    if (partner != operand.end - 1) return null;
    if (partner == operand.start + 1) return false;

    var depth: u32 = 0;
    var element = true;
    var unstarred = false;

    for (context.tokens[operand.start + 1 .. partner]) |token| {
        if (depth == 0) {
            if (token.is_keyword(.loop)) return null;

            if (element) {
                if (!unpacks(context, token)) unstarred = true;
            }

            element = token.is_punctuation(.comma);
        }

        if (control.opens_a_nesting(context, token)) depth += 1;
        if (control.closes_a_nesting(context, token)) depth -|= 1;
    }

    if (unstarred) return true;
    return null;
}

fn unpacks(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const text = context.text(token);
    if (text.len == 0) return false;
    return text[0] == '*';
}

fn self_comparison(
    context: *const Context,
    index: u32,
    compared: TokenRange,
    memo: *Memo,
) ?Finding {
    assert(index < context.tokens.len);
    assert(compared.start < compared.end);
    assert(compared.end <= context.tokens.len);

    const text = range_text(context, compared);

    for (comparison_operators) |operator| {
        const at = scan.find(&.{ .haystack = text, .needle = operator }) orelse continue;
        const left = scan.trim_ascii(text[0..at]);
        const right = scan.trim_ascii(text[at + operator.len ..]);

        assert(left.len + right.len + operator.len <= text.len);

        if (left.len == 0) return null;
        if (std.mem.findScalar(u8, left, '(') != null) return null;
        if (!std.mem.eql(u8, left, right)) return null;
        if (scan.word_in(&identity_operators, operator)) return .compares_identity;
        if (scan.word_in(&operators_fixed_on_nan, operator)) return .compares_itself;

        const operand: float_terms.Operand = .{
            .assertion = index,
            .range = operand_left(context, compared, left),
        };

        if (float_terms.admits_nan(context, &memo.floats, operand)) return null;
        return .compares_itself;
    }

    return null;
}

fn operand_left(context: *const Context, compared: TokenRange, left: []const u8) TokenRange {
    assert(compared.start < compared.end);
    assert(compared.end <= context.tokens.len);
    assert(left.len > 0);

    var start = compared.start;

    for (compared.start..compared.end - 1) |_| {
        const token = context.tokens[start];
        const precedes = token.kind == .newline or token.is_punctuation(.paren_open);
        if (!precedes) break;

        start += 1;
    }

    const offset = context.tokens[start].offset;

    assert(std.mem.startsWith(u8, context.source[offset..], left));

    const end = context.lexer_index_from(offset + @as(u32, @intCast(left.len)));

    assert(end > start);

    return .{ .end = end, .start = start };
}

fn runs_code_of_its_own(
    context: *const Context,
    condition: TokenRange,
    finding: Finding,
    memo: *Memo,
) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    switch (finding) {
        .cannot_fail, .cannot_hold => return false,
        .compares_identity => {},
        .compares_itself => if (implements_a_comparison(context, memo)) return true,
    }

    return dispatches_to_the_term(context, condition, finding);
}

fn implements_a_comparison(context: *const Context, memo: *Memo) bool {
    assert(context.tokens.len > 0);

    if (memo.implemented) |implemented| return implemented;

    const implemented = declares_a_comparison(context);

    memo.implemented = implemented;

    return implemented;
}

fn declares_a_comparison(context: *const Context) bool {
    const tokens = context.tokens;

    for (tokens, 0..) |token, position| {
        if (token.kind != .identifier) continue;
        if (position == 0) continue;

        const name = context.text(token);

        if (scan.word_in(&comparison_methods, name)) {
            const before = context.text(tokens[position - 1]);
            if (std.mem.eql(u8, before, definition_word)) return true;

            continue;
        }

        if (!scan.word_in(&comparison_traits, name)) continue;
        if (implements_on_its_line(context, token)) return true;
    }

    return false;
}

fn implements_on_its_line(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const line = context.line_span(context.line_of(token.offset));
    const opening = scan.trim_ascii(context.span_text(line));

    assert(token.offset >= line.offset);
    assert(token.end() <= line.end());

    if (opening.len <= implementation_word.len) return false;
    if (!std.mem.startsWith(u8, opening, implementation_word)) return false;

    const follower = opening[implementation_word.len];

    if (follower != '<') {
        if (!std.ascii.isWhitespace(follower)) return false;
    }

    const after = context.source[token.end()..line.end()];
    const rest = std.mem.trimStart(u8, past_generic_arguments(after), scan.ascii_whitespace);
    if (!std.mem.startsWith(u8, rest, implementation_target_word)) return false;
    if (rest.len == implementation_target_word.len) return true;
    return std.ascii.isWhitespace(rest[implementation_target_word.len]);
}

fn past_generic_arguments(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = std.mem.trimStart(u8, text, scan.ascii_whitespace);
    if (trimmed.len == 0) return trimmed;
    if (trimmed[0] != '<') return trimmed;

    var depth: u32 = 0;

    for (trimmed, 0..) |byte, index| {
        if (byte == '<') depth += 1;
        if (byte != '>') continue;

        if (index > 0) {
            if (trimmed[index - 1] == '-') continue;
        }

        assert(depth > 0);

        depth -= 1;

        if (depth == 0) return trimmed[index + 1 ..];
    }

    return trimmed[trimmed.len..];
}

fn dispatches_to_the_term(
    context: *const Context,
    condition: TokenRange,
    finding: Finding,
) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    if (!context.conventions.comparisons_dispatch_to_methods) return false;
    if (reads_a_member(context, condition)) return true;
    if (finding == .compares_identity) return false;

    const term = term_token_first(context, condition) orelse return false;
    if (term.kind != .identifier) return false;
    return binds_from_a_call(context, term);
}

fn term_token_first(context: *const Context, condition: TokenRange) ?Token {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    for (context.tokens[condition.start..condition.end]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.paren_open)) continue;
        return token;
    }

    return null;
}

fn reads_a_member(context: *const Context, condition: TokenRange) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    const tokens = context.tokens[condition.start..condition.end];

    for (tokens, 0..) |token, position| {
        if (token.is_punctuation(.dot)) return true;
        if (!token.is_punctuation(.bracket_open)) continue;
        if (position == 0) continue;

        const before = tokens[position - 1];
        if (before.kind == .identifier) return true;
        if (before.closes_a_group()) return true;
    }

    return false;
}

fn binds_from_a_call(context: *const Context, term: Token) bool {
    assert(term.kind == .identifier);
    assert(term.end() <= context.source.len);

    const declaring = context.declaration_of(term.offset) orelse return false;

    if (context.front.language != .python) {
        const declaration = declaring.as_declaration() orelse return false;
        const value = declaration.value() orelse return false;

        return value.category() == .call;
    }

    const value = python_bound_value(declaring) orelse return false;

    assert(value.span().end() <= context.source.len);

    return python_value_from_call(value);
}

fn python_bound_value(declaring: View) ?View {
    assert(declaring == .python);
    assert(declaring.index() < declaring.node_count());

    var current = declaring;

    for (0..wrap_depth_max) |_| {
        switch (current.python.kind()) {
            .ann_assign, .assign => {
                const declaration = current.as_declaration() orelse return null;

                return declaration.value();
            },
            .named_expr => return current.children().last(),
            .with_item => return current.child_first(),
            .list, .name_node, .parenthesized, .starred, .tuple => {
                current = current.parent() orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn python_value_from_call(value: View) bool {
    assert(value == .python);
    assert(value.index() < value.node_count());

    var current = value;

    for (0..wrap_depth_max) |_| {
        switch (current.python.kind()) {
            .call => return true,
            .attribute, .await, .parenthesized, .subscript => {
                current = current.child_first() orelse return false;
            },
            else => return false,
        }
    }

    return false;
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

fn expect_one_naming(
    language: Language,
    options: *const struct { named: []const u8, source: []const u8 },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.named.len > 0);

    var findings = try testing.analyze(@This(), language, options.source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), options.named) != null);
}

fn expect_naming_count(
    language: Language,
    options: *const struct { named: []const u8, source: []const u8 },
    expected: u32,
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.named.len > 0);

    var findings = try testing.analyze(@This(), language, options.source);
    defer findings.deinit();

    var named: u32 = 0;

    for (0..findings.count()) |position| {
        const message = findings.message(@intCast(position));
        if (std.mem.find(u8, message, options.named) != null) named += 1;
    }

    if (named != expected) findings.print();

    try std.testing.expectEqual(expected, named);
}

test "a trivial assert is reported" {
    try expect_count(.rust, "fn f() {\n    assert!(true);\n    assert!(value);\n}\n", 1);
}

test "a python bare assert compares a term with itself" {
    try expect_one_naming(.python, &.{
        .named = "compares a term",
        .source = "def f(keys: list[str]):\n    assert keys == keys\n",
    });
}

test "a compared call can answer differently each time" {
    const source = "def f(keys):\n    assert list(keys) == list(keys)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python bare assert keeps its message out of the condition" {
    try expect_count(.python, "def f(keys: int):\n    assert keys == keys, \"keys differ\"\n", 1);
}

test "a literal followed by values is a helper argument rather than a condition" {
    const source = "func f() {\n\tassert(1, 5, 15, colMatch)\n\tassert(0, 0, 5, " ++
        "tui.NewColorPair(1, 5, tui.AttrUndefined))\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a literal followed by a message is still reported" {
    try expect_count(.go, "func f() {\n\tassert(1, \"unreachable\")\n}\n", 1);
}

test "a literal with a message is still reported" {
    try expect_count(.rust, "fn f() {\n    assert!(true, \"unreachable\");\n}\n", 1);
}

test "a python literal with a message is still reported" {
    try expect_count(.python, "def f():\n    assert True, \"unreachable\"\n", 1);
}

test "an equality helper comparing a term with itself is reported" {
    try expect_count(.rust, "fn f() {\n    assert_eq!(x, x);\n}\n", 1);
    try expect_count(.zig, "fn f() void {\n    try std.testing.expectEqual(x, x);\n}\n", 1);
    try expect_count(.python, "def f(self):\n    self.assertEqual(x, x)\n", 1);
}

test "an equality helper comparing two terms is quiet" {
    const source = "fn f() {\n    assert_eq!(x, y);\n    assert_ne!(true, x);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a matcher given its own expected value is reported" {
    const source = "test(\"a\", () => {\n    expect(true).toBe(true);\n});\n";

    const live = "test(\"a\", () => {\n    expect(parse(x)).toBe(true);\n    " ++
        "expect(value).toBe(3);\n});\n";

    try expect_count(.javascript, source, 1);
    try testing.expect_quiet(@This(), .javascript, live);
}

test "a strict javascript comparison with itself is reported" {
    const source = "function f(a) {\n    const s = \"a\";\n    assert(s === s);\n" ++
        "    assert.ok(a > a);\n    assert.strictEqual(a, a);\n}\n";

    try expect_count(.javascript, source, 3);
}

test "a python identity with itself is reported" {
    try expect_count(.python, "def f(a):\n    assert a is a\n    assert a is not a\n", 2);
}

test "a python literal that is always truthy is reported" {
    const source = "def f():\n    assert \"s\"\n    assert [1]\n    assert not False\n";

    try expect_count(.python, source, 3);
}

test "a literal that never holds is reported" {
    try expect_one_naming(.rust, &.{
        .named = "cannot hold",
        .source = "fn f() {\n    assert!(false, \"never\");\n}\n",
    });
}

test "a literal that never holds on a path that must not run is still reported" {
    const python = "def f(client):\n    try:\n        client.run()\n    except Exception:\n" ++
        "        pass\n    else:\n        assert False\n";

    const javascript = "router.use(function (req, res, next) {\n    assert(false);\n" ++
        "});\napp.get('/bar', function () {\n    assert(0);\n});\n";

    try expect_count(.zig, "fn f() void {\n    comptime assert(false);\n}\n", 1);
    try expect_count(.python, python, 1);
    try expect_count(.javascript, javascript, 2);
}

test "a chained matcher is not a condition" {
    const source = "function f(x) {\n    expect(true).toBe(x);\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a literal that is the whole condition is reported" {
    try expect_count(.go, "func f() {\n\tassert(1)\n}\n", 1);
}

test "a two argument comparison helper is quiet" {
    const source = "fn f() void {\n    try std.testing.expectEqual(true, ready(value));\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig assertion of a bare literal is reported" {
    try expect_count(.zig, "fn f() void {\n    assert(true);\n}\n", 1);
}

test "a python assertion of a bare literal is reported" {
    try expect_count(.python, "def f():\n    assert True\n", 1);
}

test "a first argument that can fail is quiet" {
    try testing.expect_quiet(@This(), .go, "func f() {\n\tassert(ready, 5, 15, colMatch)\n}\n");
}

test "a rust message does not hide the tautology" {
    try expect_count(.rust, "fn f() {\n    assert!(a == a, \"a differs\");\n}\n", 1);
}

test "a rust tautology is reported" {
    try expect_count(.rust, "fn f() {\n    assert!(a == a);\n}\n", 1);
}

test "a self comparison checks the comparison the file implements" {
    const rust = "struct Ordered(f32);\n\nimpl PartialEq for Ordered {\n    fn eq(&self, other: " ++
        "&Self) -> bool {\n        self.0.is_nan() && other.0.is_nan()\n    }\n}\n\n" ++
        "impl PartialOrd<f32> for Ordered {\n}\n\nfn f() {\n    assert_eq!(NAN, NAN);\n" ++
        "    assert!(NAN <= NAN);\n    assert!(true);\n}\n";

    const python = "class Ordered:\n    def __eq__(self, other):\n        return True\n\n\n" ++
        "def f(a):\n    assert a == a\n    assert True\n";

    try expect_count(.rust, rust, 1);
    try expect_count(.python, python, 1);
}

test "an identity comparison ignores the comparison the file implements" {
    const methods = [_][]const u8{ "__eq__", "__ge__", "__gt__", "__le__", "__lt__", "__ne__" };

    const checks = "(self, other):\n        return False\n\n    @property\n" ++
        "    def fresh(self):\n        return object()\n\n\ndef f(self, x):\n" ++
        "    assert x is x\n    assert x is not x\n    assert (x is x), \"m\"\n" ++
        "    self.assertIs(x, x)\n    self.assertIsNot(x, x)\n    self.assertTrue(x is x)\n" ++
        "    assert x == x\n    assert x != x\n    assert x <= x\n    assert x > x\n" ++
        "    self.assertEqual(x, x)\n    assert x.fresh is x.fresh\n" ++
        "    self.assertIs(x.fresh, x.fresh)\n";

    inline for (methods) |method| {
        const source = "class Reading:\n    def " ++ method ++ checks;

        try expect_naming_count(.python, &.{ .named = "with itself", .source = source }, 6);
        try expect_count(.python, source, 6);
    }
}

test "a helper whose second argument is a message or a class compares nothing" {
    const checks = "def f(self, x):\n    self.assertIsNone(x, x)\n" ++
        "    self.assertIsNotNone(x, x)\n    self.assertIsInstance(x, x)\n" ++
        "    self.assertIsSubclass(x, x)\n";

    const implemented = "class Reading:\n    def __eq__(self, other):\n" ++
        "        return False\n\n\n" ++ checks;

    try testing.expect_quiet(@This(), .python, checks);
    try testing.expect_quiet(@This(), .python, implemented);
}

test "a derived comparison leaves a self comparison reported" {
    const source = "#[derive(PartialEq, PartialOrd)]\nstruct Ordered(f32);\n\nfn f() {\n" ++
        "    assert_eq!(a, a);\n    assert!(a <= a);\n}\n";

    try expect_count(.rust, source, 2);
}

test "a python term that reads a member runs code to compare" {
    const source = "def f(self, link, items, box):\n" ++
        "    self.assertIs(link.content_object, link.content_object)\n" ++
        "    self.assertIs(items[0], items[0])\n    assert box.value == box.value\n" ++
        "    self.assertIs(link, link)\n";

    try expect_count(.python, source, 1);
}

test "a python name bound from a call compares through its own equality" {
    const source = "def f(self):\n    constraint = UniqueConstraint(fields=[\"a\"])\n" ++
        "    count = 1\n    self.assertEqual(constraint, constraint)\n" ++
        "    assert constraint == constraint\n    self.assertEqual(count, count)\n" ++
        "    self.assertIs(constraint, constraint)\n";

    try expect_count(.python, source, 2);
}

test "a comprehension is no literal collection" {
    const source = "def f(self, statements):\n" ++
        "    self.assertFalse([sql for sql in statements])\n" ++
        "    self.assertFalse((sql for sql in statements))\n    self.assertFalse([1, 2])\n";

    try expect_count(.python, source, 2);
}

test "a python generator expression is always true" {
    const truthy = "def f(self, items):\n    assert (x for x in items)\n" ++
        "    assert (x for x in items), \"m\"\n    assert ((x for x in items))\n" ++
        "    assert not not (x for x in items)\n    assert (not x for x in items)\n" ++
        "    assert (x for x, y in items)\n    assert (lambda a, b: a for x in items)\n" ++
        "    self.assertTrue(x for x in items)\n    self.assertTrue(not x for x in items)\n" ++
        "    self.assertTrue((x for x, y in items), \"m\")\n" ++
        "    self.assertFalse(not (x for x in items))\n" ++
        "\n\nasync def g(items):\n    assert (x async for x in items)\n";

    const falsy = "def f(self, items):\n    assert not (x for x in items)\n" ++
        "    self.assertFalse(x for x in items)\n    self.assertFalse((x for x in items))\n" ++
        "    self.assertTrue(not (x for x, y in items))\n";

    const open = "def f(self, items):\n    assert [x for x in items]\n" ++
        "    assert {x for x in items}\n    assert {x: x for x in items}\n" ++
        "    assert not [x for x in items]\n    assert (x for x in items) and items\n" ++
        "    assert any(x for x in items)\n    assert list(x for x, y in items)\n" ++
        "    self.assertFalse([x for x, y in items])\n";

    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = truthy }, 12);
    try expect_count(.python, truthy, 12);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = falsy }, 4);
    try expect_count(.python, falsy, 4);
    try testing.expect_quiet(@This(), .python, open);
}

test "a generator expression is marked from its opening parenthesis" {
    const source = "def f(self, items):\n    assert (x for x in items)\n" ++
        "    assert ((x for x in items))\n    assert (x for x, y in items), \"m\"\n" ++
        "    self.assertTrue(x for x, y in items)\n" ++
        "    self.assertFalse((x for x in items), \"m\")\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 2, 12 },
        .{ 3, 13 },
        .{ 4, 12 },
        .{ 5, 20 },
        .{ 6, 22 },
    });
}

test "a zig unreachable is skipped" {
    const source = "fn f(value: u32) u32 {\n    return value orelse unreachable;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig testing expectation is read through its path" {
    const source = "test \"a\" {\n    try std.testing.expect(true);\n" ++
        "    try std.testing.expect(false);\n    try testing.expect(ready);\n}\n";

    try expect_count(.zig, source, 2);
}

test "an aliased zig expectation is read" {
    const source = "const std = @import(\"std\");\nconst expect = std.testing.expect;\n" ++
        "const expectEqual = std.testing.expectEqual;\n\ntest \"a\" {\n" ++
        "    try expect(true);\n    try expect(x == x);\n    try expectEqual(x, x);\n" ++
        "    try expect(ready);\n}\n";

    try expect_count(.zig, source, 3);
}

test "a zig assertion called through a renamed alias is read as the name it renames" {
    const renamed = "const std = @import(\"std\");\nconst check = std.debug.assert;\n\n" ++
        "fn f() void {\n    check(true);\n}\n";

    const same = "const std = @import(\"std\");\nconst same = std.testing.expectEqual;\n\n" ++
        "test \"same\" {\n    const x: u32 = 1;\n    try same(x, x);\n}\n";

    const unrelated = "const check = validate;\n\nfn validate(condition: bool) void {\n" ++
        "    _ = condition;\n}\n\nfn f() void {\n    check(true);\n}\n";

    try expect_one_naming(.zig, &.{ .named = "cannot fail", .source = renamed });
    try expect_one_naming(.zig, &.{ .named = "compares a term with itself", .source = same });
    try testing.expect_quiet(@This(), .zig, unrelated);
}

test "a zig expect on a receiver other than testing is not an expectation" {
    const source = "fn f(parser: *Parser) !void {\n    try parser.expect(true);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a typed zig equality helper compares its two values" {
    const source = "test \"a\" {\n    try std.testing.expectEqualSlices(u8, x, x);\n" ++
        "    try std.testing.expectEqualSentinel(u8, 0, x, x);\n" ++
        "    try std.testing.expectEqualSlices(u8, x, y);\n" ++
        "    try std.testing.expectEqualSlices(u8, u8, x);\n}\n";

    try expect_count(.zig, source, 2);
}

test "a float compared with itself checks for not a number" {
    const zig = "fn f(x: f32, n: u32) void {\n    assert(x == x);\n    assert(x != x);\n" ++
        "    assert(x <= x);\n    try std.testing.expectEqual(x, x);\n    assert(x < x);\n" ++
        "    assert(n == n);\n}\n";

    const rust = "fn f(x: f64) {\n    assert_eq!(x, x);\n    assert!(x == x);\n}\n";
    const python = "def f(x: float):\n    assert x == x\n    assert x is x\n";

    try expect_count(.zig, zig, 2);
    try testing.expect_quiet(@This(), .rust, rust);
    try expect_count(.python, python, 1);
}

test "a python parenthesised tuple cannot fail" {
    const source = "def f(x, y):\n    assert (x, y)\n    assert (x,)\n    assert (x, y), \"m\"\n" ++
        "    assert ((x, y))\n    assert (x)\n    assert (x), \"m\"\n";

    const helper = "class T:\n    def test(self, x):\n        self.assertTrue(x, \"m\")\n";

    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = source }, 4);
    try expect_count(.python, source, 4);
    try testing.expect_quiet(@This(), .python, helper);
}

test "a negated literal is judged by its value" {
    const zig = "fn f() void {\n    assert(!false);\n    std.debug." ++ "assert(!true);\n" ++
        "    assert(!ready);\n}\n";

    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = zig }, 1);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = zig }, 1);
    try expect_count(.zig, zig, 2);
    try expect_count(.rust, "fn f() {\n    assert!(!false);\n    assert!(!ready);\n}\n", 1);
    try expect_count(.javascript, "function f() {\n    assert(!true);\n}\n", 1);
}

test "a python string literal is judged by its content" {
    const empty = "def f(x):\n    assert b\"\"\n    assert r\"\"\n    assert u\"\"\n" ++
        "    assert rb\"\"\n    assert \"\"\"\"\"\"\n    assert f\"\"\n    assert \"\" \"\"\n";

    const filled = "def f(x):\n    assert f\"text\"\n    assert F\"text\", \"m\"\n" ++
        "    assert rf\"text\"\n    assert f\"value {x}\"\n    assert t\"text\"\n" ++
        "    assert t\"\"\n    assert \"a\" \"\"\n";

    const open = "def f(x):\n    assert f\"{x}\"\n    assert f\"{x}\" \"\"\n" ++
        "    assert f\"{x:>{x}}\"\n";

    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = empty }, 7);
    try expect_count(.python, empty, 7);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = filled }, 7);
    try expect_count(.python, filled, 7);
    try testing.expect_quiet(@This(), .python, open);
}

test "a python string that holds only a line continuation is empty" {
    const empty = "def f(x):\n    assert \"\\\n\"\n    assert b\"\\\n\"\n" ++
        "    assert \"\"\"\\\n\"\"\"\n    assert \"\\\n\" \"\\\n\"\n" ++
        "    assert f\"\\\n\"\n    assert \"\\\n\\\n\"\n    assert \"\\\r\n\"\n";

    const filled = "def f(x):\n    assert r\"\\\n\"\n    assert rf\"\\\n\"\n" ++
        "    assert \"\\\na\"\n    assert \"\\\n\" \"a\"\n    assert f\"\\\na\"\n" ++
        "    assert \"\\t\"\n    assert \"\\\\\"\n";

    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = empty }, 7);
    try expect_count(.python, empty, 7);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = filled }, 7);
    try expect_count(.python, filled, 7);
    try testing.expect_quiet(@This(), .python, "def f(x):\n    assert f\"{x}\\\n\"\n");
}

test "a python constant is judged by its truth value" {
    const truthy = "def f():\n    assert 2\n    assert 1.0\n    assert -1\n    assert 0x10\n" ++
        "    assert ...\n    assert Ellipsis\n    assert not 0\n    assert not None\n" ++
        "    assert not \"\"\n    assert lambda: 0\n    assert {1: 2}\n    assert {1}\n" ++
        "    assert 1j\n    assert True, 5\n";

    const falsy = "def f():\n    assert \"\"\n    assert []\n    assert ()\n    assert {}\n" ++
        "    assert None\n    assert 0.0\n    assert 0x0\n    assert 0e5\n    assert -0\n" ++
        "    assert not not 0\n";

    const open = "def f(x, items, options):\n    assert [*items]\n    assert -x\n" ++
        "    assert {**options}\n    assert x\n    assert not x\n";

    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = truthy }, 14);
    try expect_count(.python, truthy, 14);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = falsy }, 10);
    try expect_count(.python, falsy, 10);
    try testing.expect_quiet(@This(), .python, open);
}

test "a helper that asserts falsehood inverts the finding" {
    const source = "class T:\n    def test(self):\n        self.assertFalse(True)\n" ++
        "        self.assertFalse(0)\n        self.assertTrue(None)\n";

    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = source }, 2);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = source }, 1);
}

test "a comma inside a format string field does not end the condition" {
    const filled = "def f(a, b):\n    assert f\"x{a, b}\"\n";
    const compared = "def f(a, b, x):\n    assert (f\"{a, b}\" == x)\n";

    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = filled }, 1);
    try expect_count(.python, filled, 1);
    try testing.expect_quiet(@This(), .python, compared);
}

test "an equality helper followed by a comment on its line is judged by its arguments" {
    const source = "import unittest\n\n\nclass Chunks(unittest.TestCase):\n" ++
        "    def test_consumed(self):\n        chunks = []\n" ++
        "        self.assertEqual(len(chunks), 0)  # All chunks were consumed.\n";

    const compared = "import unittest\n\n\nclass Chunks(unittest.TestCase):\n" ++
        "    def test_consumed(self):\n        chunks = []\n" ++
        "        self.assertEqual(chunks, chunks)  # Compared with itself.\n";

    try testing.expect_quiet(@This(), .python, source);
    try expect_count(.python, compared, 1);
}

test "a helper called inside another call is judged by its own arguments" {
    const distinct = "from numpy.testing import assert_raises, assert_string_equal\n\n\n" ++
        "def check():\n" ++
        "    assert_raises(AssertionError, lambda: assert_string_equal(\"aaa\", \"a+b\"))\n";

    const same = "from numpy.testing import assert_equal, assert_raises\n\n\n" ++
        "def check(chunks: list[str]):\n" ++
        "    assert_raises(AssertionError, lambda: assert_equal(chunks, chunks))\n";

    try testing.expect_quiet(@This(), .python, distinct);
    try expect_count(.python, same, 1);
}

test "a comment after an assert statement leaves its condition alone" {
    const literal = "def f():\n    assert True  # Always.\n";
    const tuple = "def f(a, b):\n    assert (a, b)  # A tuple.\n";

    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = literal }, 1);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = tuple }, 1);
}

test "a bound guaranteed by the type is reported" {
    const zig_trivial = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn f(now: u64, count: u32, rows: []const u8) void {\n" ++
        "    assert(now <= std.math.maxInt(u64));\n" ++
        "    assert(count >= 0);\n" ++
        "    assert(rows.len >= 0);\n" ++
        "    assert(count < 0);\n}\n";

    const zig_real = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn f(rows: []const u8, signed: i32) void {\n" ++
        "    assert(rows.len <= std.math.maxInt(u32));\n" ++
        "    assert(signed >= 0);\n}\n";

    const python = "def f(rows):\n    assert len(rows) >= 0\n    assert len(rows) < 0\n" ++
        "    assert len(rows) > 0\n";

    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = zig_trivial }, 3);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = zig_trivial }, 1);
    try testing.expect_quiet(@This(), .zig, zig_real);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = python }, 1);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = python }, 1);
    try expect_count(.python, python, 2);
}

test "a constant boolean operand or literal comparison is reported" {
    const zig = "fn f(ready: bool, x: bool) void {\n    assert(ready or true);\n" ++
        "    assert(ready and false);\n    assert(1920 > 0);\n    assert(x or !x);\n}\n";

    const python = "def f(mode):\n    assert mode == \"r\" or \"w\"\n" ++
        "    assert 1920 > 0\n";

    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = zig }, 2);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = zig }, 1);
    try expect_count(.zig, zig, 3);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = python }, 2);
    try expect_count(.python, python, 2);
}

test "an inferred, captured, field, or dereferenced float checks for NaN" {
    const zig = "const Point = struct {\n    x: f64,\n    y: f64,\n};\n\n" ++
        "fn f(a: f64, b: f64, values: []const f64, point: Point, ptr: *const f64) void {\n" ++
        "    const ratio = a / b;\n    assert(ratio == ratio);\n" ++
        "    for (values) |value| {\n        assert(value == value);\n    }\n" ++
        "    assert(point.x == point.x);\n    assert(ptr.* == ptr.*);\n}\n";

    const python = "from typing import Optional\n\n\n" ++
        "def f(a: float, b: float, maybe: Optional[float]):\n" ++
        "    ratio = a / b\n    assert ratio == ratio\n    assert maybe == maybe\n" ++
        "    assert maybe is maybe\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.python, python, 1);
}

test "a python name bound from a call across attributes, unpacking, with, or parens is quiet" {
    const source = "async def f(frame):\n" ++
        "    flags = frame.copy().flags\n    assert flags == flags\n" ++
        "    left, right = make()\n    assert left == left\n    assert right == right\n" ++
        "    with make() as held:\n        assert held == held\n" ++
        "    if found := make():\n        assert found == found\n" ++
        "    awaited = await make()\n    assert awaited == awaited\n" ++
        "    grouped = (make())\n    assert grouped == grouped\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a bound guaranteed by a zig local const or var is reported" {
    const trivial = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn f(text: []const u8) void {\n" ++
        "    const held: u32 = @intCast(text.len);\n" ++
        "    var wide: u64 = held;\n" ++
        "    const count: usize = text.len;\n" ++
        "    const signed: i32 = 0;\n" ++
        "    assert(held <= std.math.maxInt(u32));\n" ++
        "    assert(held >= 0);\n" ++
        "    assert(held < 0);\n" ++
        "    assert(wide >= 0);\n" ++
        "    assert(wide <= std.math.maxInt(u64));\n" ++
        "    assert(count >= 0);\n" ++
        "    assert(count < 0);\n" ++
        "    assert(count <= std.math.maxInt(usize));\n" ++
        "    assert(signed >= std.math.minInt(i32));\n" ++
        "    wide += 1;\n}\n";

    const real = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn f(text: []const u8) void {\n" ++
        "    const held: u32 = @intCast(text.len);\n" ++
        "    var wide: u64 = held;\n" ++
        "    const count: usize = text.len;\n" ++
        "    const signed: i32 = 0;\n" ++
        "    assert(held <= std.math.maxInt(u16));\n" ++
        "    assert(held > 0);\n" ++
        "    assert(wide <= std.math.maxInt(u32));\n" ++
        "    assert(count <= std.math.maxInt(u32));\n" ++
        "    assert(count > 0);\n" ++
        "    assert(signed >= 0);\n" ++
        "    wide += 1;\n}\n";

    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = trivial }, 7);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = trivial }, 2);
    try expect_count(.zig, trivial, 9);
    try testing.expect_quiet(@This(), .zig, real);
}

test "a zig expectation called through a renamed std.testing alias is read" {
    const direct = "const std = @import(\"std\");\nconst t = std.testing;\n\n" ++
        "test \"a\" {\n    try t.expect(true);\n    try t.expect(false);\n" ++
        "    try t.expect(ready);\n}\n";

    const chained = "const zig_std = @import(\"std\");\nconst t = zig_std.testing;\n" ++
        "const u = t;\n\ntest \"a\" {\n    try u.expect(true);\n}\n";

    const imported = "const t = @import(\"std\").testing;\n\n" ++
        "test \"a\" {\n    try t.expect(true);\n}\n";

    const local = "const std = @import(\"std\");\n\ntest \"a\" {\n" ++
        "    const t = std.testing;\n    try t.expect(true);\n}\n";

    const member_alias = "const std = @import(\"std\");\nconst t = std.testing;\n" ++
        "const dbg = std.debug;\npub const expect = t.expect;\nconst check = t.expect;\n" ++
        "const verify = dbg.assert;\nconst same = t.expectEqual;\n\n" ++
        "test \"a\" {\n    const x: u32 = 1;\n    try expect(true);\n" ++
        "    try check(false);\n    verify(true);\n    try same(x, x);\n}\n";

    const quiet = "const std = @import(\"std\");\nconst t = std.testing;\n\n" ++
        "fn parse(parser: *Parser) !void {\n    try parser.expect(true);\n" ++
        "    try parser.t.expect(true);\n}\n\n" ++
        "fn shadowed(t: *Parser) !void {\n    try t.expect(true);\n}\n";

    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = direct }, 1);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = direct }, 1);
    try expect_count(.zig, direct, 2);
    try expect_count(.zig, chained, 1);
    try expect_count(.zig, imported, 1);
    try expect_count(.zig, local, 1);
    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = member_alias }, 2);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = member_alias }, 1);
    try expect_naming_count(.zig, &.{ .named = "compares a term", .source = member_alias }, 1);
    try expect_count(.zig, member_alias, 4);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a python bitwise inversion, chained literal comparison, or constant conditional is judged" {
    const truthy = "def f(self, x, y, ready):\n" ++
        "    assert ~0\n    assert ~1\n    assert ~True\n    assert ~False\n" ++
        "    assert ~(-2)\n    assert ~~1\n    assert -~0\n    assert not ~(-1)\n" ++
        "    assert 1 < 2 < 3\n    assert 1 == 1 == 1\n    assert 1 < 2 == 2 <= 3 != 4\n" ++
        "    assert -1 < 0 < 1\n    assert ~1 < ~0 < 0\n" ++
        "    assert 1 if x else 2\n    assert \"a\" if x else [1]\n" ++
        "    assert 1 if True else 0\n    assert 0 if False else 1\n" ++
        "    assert 1 if x else 2 if y else 3\n    assert not 0 if x else 2\n" ++
        "    assert (1 if x else 2) or ready\n    assert lambda: 1 if x else 0\n" ++
        "    self.assertFalse(0 if x else None)\n";

    const falsy = "def f(self, x, ready):\n" ++
        "    assert ~(-1)\n    assert ~-1\n    assert ~~0\n    assert not ~0\n" ++
        "    assert not ~True\n    assert not ~False\n" ++
        "    assert 2 > 1 > 3\n    assert 1 < 2 > 5\n    assert 1 > 2 < 3\n" ++
        "    assert not (1 < 2 < 3)\n    assert not 1 < 2 < 3\n" ++
        "    assert 0 if x else 0\n    assert False if x else None\n" ++
        "    assert \"\" if x else []\n    assert 0 if True else 1\n" ++
        "    assert 1 if False else 0\n    assert not (1 if x else 2)\n" ++
        "    assert (0 if x else False) and ready\n" ++
        "    self.assertFalse(1 if x else 2)\n";

    const open = "def f(x, y, cond, rows, items):\n" ++
        "    assert ~x\n    assert ~1.0\n    assert 0 <= x < 10\n" ++
        "    assert 1 < x < 3\n    assert 0 <= len(rows) < 10\n" ++
        "    assert 1 < 2 in items\n    assert 1 < 2 < x\n" ++
        "    assert 1 if x else 0\n    assert x if cond else 1\n" ++
        "    assert 1 if cond else x\n    assert x if True else 0\n" ++
        "    assert 1 if False else x\n    assert not 1 if x else 2\n" ++
        "    assert 1 if x else 2 if y else 0\n    assert True or x if cond else False\n";

    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = truthy }, 22);
    try expect_count(.python, truthy, 22);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = falsy }, 19);
    try expect_count(.python, falsy, 19);
    try testing.expect_quiet(@This(), .python, open);
}

test "a zig literal condition behind a comptime prefix is reported" {
    const truthy = "const std = @import(\"std\");\nconst t = std.testing;\n\n" ++
        "fn f(ready: bool) !void {\n    assert(comptime true);\n" ++
        "    assert(comptime !false);\n    assert(!(comptime false));\n" ++
        "    assert((comptime true));\n    assert((comptime (true)));\n" ++
        "    assert(comptime ready or true);\n" ++
        "    try std.testing.expect(comptime true);\n" ++
        "    try t.expect(comptime true);\n}\n";

    const falsy = "fn f() void {\n    assert(comptime false);\n" ++
        "    assert(comptime !true);\n}\n";

    const quiet = "fn f(comptime ready: bool) void {\n    assert(comptime ready);\n}\n";
    const python = "def f(comptime):\n    assert comptime\n";

    try expect_naming_count(.zig, &.{ .named = "cannot fail", .source = truthy }, 8);
    try expect_count(.zig, truthy, 8);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = falsy }, 2);
    try expect_count(.zig, falsy, 2);
    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_quiet(@This(), .python, python);
}

test "a python non-assertion helper named ok, ensure, expect, or debug_assert is quiet" {
    const quiet = "def f(self, tokenizer):\n    ok(1)\n    ensure(True)\n" ++
        "    expect(True)\n    debug_assert(True)\n" ++
        "    tokenizer.expect(\"IDENTIFIER\")\n";

    const trivial = "def f(self):\n    self.assertTrue(\"x\")\n    self.assertFalse(0)\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, trivial, 2);
}

test "a javascript invariant call with a constant condition is reported" {
    const source = "function f(ready) {\n" ++
        "    invariant(true);\n" ++
        "    invariant(false, \"unreachable\");\n" ++
        "    invariant(ready, \"must be ready\");\n}\n";

    try expect_naming_count(.javascript, &.{ .named = "cannot fail", .source = source }, 1);
    try expect_naming_count(.javascript, &.{ .named = "cannot hold", .source = source }, 1);
    try expect_count(.javascript, source, 2);
}

test "a javascript negated matcher handed the same term is reported" {
    const reported = "test(\"self\", () => {\n" ++
        "    expect(x).not.toBe(x);\n" ++
        "    expect([]).not.toBe([]);\n" ++
        "    expect({}).not.toBe({});\n});\n";

    const quiet = "test(\"settled\", async () => {\n" ++
        "    await expect(x).resolves.toBe(x);\n" ++
        "    await expect(x).rejects.toBe(x);\n" ++
        "    expect(x).not.toBe(y);\n});\n";

    try expect_naming_count(.typescript, &.{ .named = "compares a term", .source = reported }, 3);
    try expect_count(.typescript, reported, 3);
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "a typescript number or javascript division self-comparison checks for NaN" {
    const quiet_ts = "function f(x: number, y: number | undefined, w?: number, " ++
        "u: null | number) {\n" ++
        "    assert(x === x);\n" ++
        "    assert(x !== x);\n" ++
        "    assert(y === y);\n" ++
        "    assert(w === w);\n" ++
        "    assert(u === u);\n}\n";

    const quiet_js = "function f(x, y) {\n" ++
        "    const half = x / 2;\n" ++
        "    assert(half === half);\n" ++
        "    const ratio = x / y\n" ++
        "    assert(ratio !== ratio)\n}\n";

    const reported_ts = "function f(s: string, b: bigint, c: bigint, x: number, " ++
        "xs: number[]) {\n" ++
        "    const q = b / c;\n" ++
        "    assert(s === s);\n" ++
        "    assert(b === b);\n" ++
        "    assert(q === q);\n" ++
        "    assert(xs === xs);\n" ++
        "    assert(x < x);\n" ++
        "    assert(x > x);\n}\n";

    try testing.expect_quiet(@This(), .typescript, quiet_ts);
    try testing.expect_quiet(@This(), .javascript, quiet_js);
    try expect_count(.typescript, reported_ts, 6);
}

test "a javascript literal assertion judges only true, 1, false, and 0" {
    const reported = "function f() {\n" ++
        "    assert(true);\n" ++
        "    assert(1);\n" ++
        "    assert(false);\n" ++
        "    assert(0);\n" ++
        "    assert(!0);\n" ++
        "    assert(!false);\n}\n";

    const quiet = "function f() {\n" ++
        "    assert.ok(\"skip\");\n" ++
        "    assert(\"ignore\");\n" ++
        "    assert(`teleport`);\n" ++
        "    assert(2);\n" ++
        "    assert({});\n" ++
        "    assert(null);\n" ++
        "    assert(function (el) { return el; });\n}\n";

    try expect_naming_count(.javascript, &.{ .named = "cannot fail", .source = reported }, 4);
    try expect_naming_count(.javascript, &.{ .named = "cannot hold", .source = reported }, 2);
    try expect_count(.javascript, reported, 6);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "prop_assert, testify Truef/Falsef, odin ensure, and node assert.strict report" {
    const rust = "fn f() {\n    prop_assert!(true);\n}\n";

    const go = "package main\n\nfunc f(t *testing.T) {\n" ++
        "\tassert.Truef(t, true, \"m\")\n\tassert.Falsef(t, false, \"m\")\n}\n";

    const odin = "package main\n\nimport \"core:testing\"\n\n" ++
        "f :: proc(t: ^testing.T, x: int) {\n" ++
        "\tensure(true)\n\tensure(false, \"never\")\n\tensure(x == x)\n" ++
        "\ttesting.expect(t, true)\n}\n";

    const node = "const assert = require('node:assert');\n\n" ++
        "function f(a) {\n    assert.strict.ok(true);\n    assert.strict(true);\n" ++
        "    assert.strict.equal(a, a);\n}\n";

    const ts_typed = "declare function assert<T>(v: T): asserts v;\n\n" ++
        "function f() {\n    assert<boolean>(true);\n    expect<boolean>(true).toBe(true);\n}\n";

    try expect_count(.rust, rust, 1);
    try expect_count(.go, go, 2);
    try expect_count(.odin, odin, 4);
    try expect_count(.javascript, node, 3);
    try expect_count(.typescript, ts_typed, 2);
}

test "a generic or untyped parameter self-comparison is quiet because NaN fails it" {
    const zig_quiet = "fn f(x: anytype) void {\n    assert(x == x);\n}\n" ++
        "fn g(comptime T: type, x: T) void {\n    assert(x == x);\n}\n";

    const rust_quiet = "fn f<T: PartialEq>(x: T) {\n    assert!(x == x);\n" ++
        "    assert_eq!(x, x);\n}\n";

    const go_quiet = "package main\n\nfunc f[T comparable](x T) {\n\tassert(x == x)\n}\n";
    const odin_quiet = "package main\n\nf :: proc(x: $T) {\n\tassert(x == x)\n}\n";
    const ts_quiet = "function f<T>(x: T) {\n    assert(x === x);\n}\n";

    const py_quiet = "def f(x):\n    assert x == x\n\n" ++
        "def g(x: Decimal, y: complex):\n    assert x == x\n    assert y == y\n";

    const js_quiet = "function f(x) {\n    assert(x === x);\n    assert(x !== x);\n}\n";

    const js_reported = "function f(x) {\n    assert.strictEqual(x, x);\n" ++
        "    assert.equal(x, x);\n    expect(x).toBe(x);\n}\n";

    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try testing.expect_quiet(@This(), .odin, odin_quiet);
    try testing.expect_quiet(@This(), .typescript, ts_quiet);
    try testing.expect_quiet(@This(), .python, py_quiet);
    try testing.expect_quiet(@This(), .javascript, js_quiet);
    try expect_count(.javascript, js_reported, 3);
}

test "TIGER-596 a local computed from floats that is no float still reports" {
    const zig_reported = "fn f(a: f64, b: f64, values: []const f64) void {\n" ++
        "    const n = @as(u32, @intFromFloat(a));\n" ++
        "    assert(n == n);\n" ++
        "    const bigger = a > b;\n" ++
        "    assert(bigger == bigger);\n" ++
        "    const missing = std.math.isNan(a);\n" ++
        "    assert(missing == missing);\n" ++
        "    const count = values.len;\n" ++
        "    assert(count == count);\n" ++
        "    const both = a > 0.5 and b > 0.5;\n" ++
        "    assert(both == both);\n" ++
        "    const picked = if (a > b) 1 else 2;\n" ++
        "    assert(picked == picked);\n" ++
        "}\n";

    const zig_quiet = "fn half(a: f64) f64 {\n" ++
        "    return a / 2;\n" ++
        "}\n" ++
        "\n" ++
        "fn f(a: f64, b: f64, values: []const f64, count: u32) void {\n" ++
        "    const scaled = (a + b) * 2;\n" ++
        "    assert(scaled == scaled);\n" ++
        "    const wide = @as(f64, @floatFromInt(count));\n" ++
        "    assert(wide == wide);\n" ++
        "    const picked = if (a > b) a else b;\n" ++
        "    assert(picked == picked);\n" ++
        "    const first = values[0];\n" ++
        "    assert(first == first);\n" ++
        "    const root = @sqrt(a);\n" ++
        "    assert(root == root);\n" ++
        "    const called = half(1);\n" ++
        "    assert(called == called);\n" ++
        "    const copied = scaled;\n" ++
        "    assert(copied == copied);\n" ++
        "}\n";

    const python_reported = "def f(a: float, b: float):\n" ++
        "    bigger = a > b\n" ++
        "    assert bigger == bigger\n" ++
        "    neither = not a / b\n" ++
        "    assert neither == neither\n" ++
        "    inside = a / b in seen\n" ++
        "    assert inside == inside\n";

    const python_quiet = "def f(a: float, b: float, maybe: float | None, " ++
        "either: Union[int, float]):\n" ++
        "    total = a + b\n" ++
        "    assert total == total\n" ++
        "    picked = a / b if b else 0\n" ++
        "    assert picked == picked\n" ++
        "    assert maybe == maybe\n" ++
        "    assert either == either\n";

    try expect_count(.zig, zig_reported, 6);
    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try expect_count(.python, python_reported, 3);
    try testing.expect_quiet(@This(), .python, python_quiet);
}

test "TIGER-986 a script local that a division feeds without being a number reports" {
    const reported = "const data = { count: 3 };\n" ++
        "function f() {\n" ++
        "    const truncated = data.count / 2 | 0;\n" ++
        "    assert(truncated === truncated);\n" ++
        "    const positive = data.count / 2 > 0;\n" ++
        "    assert(positive === positive);\n" ++
        "    const label = String(data.count / 2);\n" ++
        "    assert(label === label);\n" ++
        "    const pair = [data.count / 2];\n" ++
        "    assert(pair === pair);\n" ++
        "    const box = { half: data.count / 2 };\n" ++
        "    assert(box === box);\n" ++
        "    const fixed = (data.count / 2).toFixed(1);\n" ++
        "    assert(fixed === fixed);\n" ++
        "    const doubled = ~~(data.count / 2);\n" ++
        "    assert(doubled === doubled);\n" ++
        "    const text = \"half \" + data.count / 2;\n" ++
        "    assert(text === text);\n" ++
        "}\n";

    const quiet = "const data = { count: 3, total: 4 };\n" ++
        "function f(flag) {\n" ++
        "    const nested = (data.count + data.total) / 2;\n" ++
        "    assert(nested === nested);\n" ++
        "    const rounded = Math.round(data.count / 2);\n" ++
        "    assert(rounded === rounded);\n" ++
        "    const picked = data.flag ? data.count / 2 : 0;\n" ++
        "    assert(picked === picked);\n" ++
        "    const kept = data.count / 2 || 0;\n" ++
        "    assert(kept === kept);\n" ++
        "    const parsed = parseFloat(data.text);\n" ++
        "    assert(parsed === parsed);\n" ++
        "}\n";

    try expect_count(.javascript, reported, 8);
    try expect_count(.typescript, reported, 8);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "TIGER-1407 a parameter reached through a pattern or an outer header admits NaN" {
    const typescript = "class Box<T> {\n" ++
        "    check(x: T) {\n" ++
        "        assert(x === x);\n" ++
        "    }\n" ++
        "}\n" ++
        "function f<T>(x: T | undefined) {\n" ++
        "    assert(x === x);\n" ++
        "}\n" ++
        "function k<T>([b]: T[]) {\n" ++
        "    assert(b === b);\n" ++
        "}\n" ++
        "function h({ a, d: renamed }: { a: number; d?: number }) {\n" ++
        "    assert(a === a);\n" ++
        "    assert(renamed === renamed);\n" ++
        "}\n" ++
        "function m({ n }) {\n" ++
        "    assert(n === n);\n" ++
        "}\n";

    const typescript_reported = "function f<T extends string>(x: T) {\n" ++
        "    assert(x === x);\n" ++
        "}\n" ++
        "function m({ s }: { s: string }) {\n" ++
        "    assert(s === s);\n" ++
        "}\n" ++
        "function n<T>(x: readonly T[]) {\n" ++
        "    assert(x === x);\n" ++
        "}\n";

    const javascript = "function h({ a }) {\n" ++
        "    assert(a === a);\n" ++
        "}\n" ++
        "function k([b]) {\n" ++
        "    assert(b === b);\n" ++
        "}\n" ++
        "const m = ({ c = 0 }) => {\n" ++
        "    assert(c === c);\n" ++
        "};\n" ++
        "function n({ d: renamed }) {\n" ++
        "    assert(renamed === renamed);\n" ++
        "}\n";

    const rust = "fn g(x: impl PartialEq) {\n" ++
        "    assert!(x == x);\n" ++
        "}\n" ++
        "fn k(x: &impl PartialOrd) {\n" ++
        "    assert!(x <= x);\n" ++
        "}\n";

    const go = "package main\n" ++
        "\n" ++
        "func (b Box[T]) check(x T) {\n" ++
        "\\tassert(x == x)\n" ++
        "}\n" ++
        "\n" ++
        "func (b *Pair[K, V]) check(x V) {\n" ++
        "\\tassert(x == x)\n" ++
        "}\n";

    const zig = "fn Box(comptime T: type) type {\n" ++
        "    return struct {\n" ++
        "        fn check(x: T) void {\n" ++
        "            assert(x == x);\n" ++
        "        }\n" ++
        "    };\n" ++
        "}\n";

    const odin = "package main\n" ++
        "\n" ++
        "f :: proc($T: typeid, x: T) {\n" ++
        "\\tassert(x == x)\n" ++
        "}\n";

    const python = "T = TypeVar(\"T\")\n" ++
        "\n" ++
        "\n" ++
        "def f(x: T):\n" ++
        "    assert x == x\n" ++
        "\n" ++
        "\n" ++
        "def g[U](x: U):\n" ++
        "    assert x == x\n" ++
        "\n" ++
        "\n" ++
        "def h(pair):\n" ++
        "    first, second = pair\n" ++
        "    assert first == first\n";

    const python_reported = "S = TypeVar(\"S\", bound=str)\n" ++
        "\n" ++
        "\n" ++
        "def f(x: S, y: list[float]):\n" ++
        "    assert x == x\n" ++
        "    assert y == y\n";

    try testing.expect_quiet(@This(), .typescript, typescript);
    try expect_count(.typescript, typescript_reported, 3);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .python, python);
    try expect_count(.python, python_reported, 2);
}

test "rust conjunction with a constant right operand reports cannot hold" {
    const source = "fn f(ready: bool, other: bool, x: u32) {\n" ++
        "    assert!(ready && false);\n" ++
        "    debug_assert!(ready && false);\n" ++
        "    assert!(x == 1 && false);\n" ++
        "    assert!(ready && 1 > 2);\n" ++
        "    assert!(other && ready && false);\n}\n";

    try expect_naming_count(.rust, &.{ .named = "cannot hold", .source = source }, 5);
    try expect_count(.rust, source, 5);
}

test "type-bound tautologies report in rust, go, and odin" {
    const rust = "fn f(x: u32, z: u8, y: i32, items: &[u8]) {\n" ++
        "    assert!(x >= 0);\n    assert!(items.len() >= 0);\n    assert!(z <= 255);\n" ++
        "    assert!(z < 0);\n    assert!(x <= u32::MAX);\n    assert!(y >= 0);\n" ++
        "    assert!(z <= 254);\n}\n";

    const go = "package main\n\nfunc f(x uint32, y int32, items []byte) {\n" ++
        "\tassert(len(items) >= 0)\n\tassert(len(items) < 0)\n\tassert(x >= 0)\n" ++
        "\tassert(y >= 0)\n}\n";

    const odin = "package main\n\nf :: proc(x: u32, z: u8, y: i32, items: []u8) {\n" ++
        "\tassert(x >= 0)\n\tassert(len(items) >= 0)\n\tassert(z <= 255)\n" ++
        "\tassert(x <= max(u32))\n\tassert(y >= 0)\n}\n";

    try expect_naming_count(.rust, &.{ .named = "cannot fail", .source = rust }, 4);
    try expect_naming_count(.rust, &.{ .named = "cannot hold", .source = rust }, 1);
    try expect_count(.rust, rust, 5);
    try expect_naming_count(.go, &.{ .named = "cannot fail", .source = go }, 2);
    try expect_naming_count(.go, &.{ .named = "cannot hold", .source = go }, 1);
    try expect_count(.go, go, 3);
    try expect_naming_count(.odin, &.{ .named = "cannot fail", .source = odin }, 4);
    try expect_count(.odin, odin, 4);
}

test "TIGER-1429 the declaration in scope decides the type of a compared name" {
    const Case = struct { language: Language, text: []const u8 };

    const quiet = [_]Case{
        .{
            .language = .rust,
            .text = "fn f(x: u32) {\n    let x = x as i64 - 5;\n" ++
                "    assert!(x >= 0);\n}\n",
        },
        .{
            .language = .rust,
            .text = "fn f(x: u32, value: Option<i32>) {\n" ++
                "    if let Some(x) = value { assert!(x >= 0); }\n" ++
                "    for x in -5i32..5 { assert!(x >= 0); }\n" ++
                "    match value { Some(x) => assert!(x >= 0), None => {} }\n" ++
                "    let check = |x: i32| assert!(x >= 0);\n}\n",
        },
        .{
            .language = .rust,
            .text = "fn f(x: u32) {\n    fn g(x: i8) { assert!(x >= 0); }\n" ++
                "    let Some(x) = signed() else { return };\n    assert!(x >= 0);\n}\n",
        },
        .{
            .language = .go,
            .text = "package main\n\nfunc f(x uint32) {\n" ++
                "\tif x := int(x) - 5; x < 3 {\n\t\tassert(x >= 0)\n\t}\n" ++
                "\tfor _, x := range []int{-1, 2} {\n\t\tassert(x >= 0)\n\t}\n}\n",
        },
        .{
            .language = .go,
            .text = "package main\n\ntype uintptr int\n\n" ++
                "func f(x uintptr) {\n\tassert(x >= 0)\n}\n",
        },
        .{
            .language = .odin,
            .text = "package main\n\nf :: proc(x: u32) {\n" ++
                "\tx := int(x) - 5\n\tassert(x >= 0)\n" ++
                "\tfor x in -5..<5 {\n\t\tassert(x >= 0)\n\t}\n}\n",
        },
        .{
            .language = .zig,
            .text = "fn f(items: []const i32) void {\n" ++
                "    {\n        const x: u32 = 1;\n        _ = x;\n    }\n" ++
                "    for (items) |x| assert(x >= 0);\n}\n",
        },
    };

    const reported = [_]Case{
        .{
            .language = .rust,
            .text = "fn f(x: i64) {\n" ++
                "    { let x: u8 = 1; assert!(x <= 255); }\n" ++
                "    let check = |x: u32| assert!(x >= 0);\n}\n",
        },
        .{
            .language = .go,
            .text = "package main\n\nfunc f(x int64) {\n" ++
                "\t{\n\t\tvar w, x uint8 = 1, 2\n\t\tassert(x <= 255)\n\t\t_ = w\n\t}\n" ++
                "\t_ = func(x uint32) { assert(x >= 0) }\n}\n",
        },
        .{
            .language = .odin,
            .text = "package main\n\nf :: proc(x: i64) {\n" ++
                "\t{\n\t\tx: u8 = 1\n\t\tassert(x <= 255)\n\t}\n" ++
                "\tg :: proc(w, x: u32) { assert(x >= 0) }\n}\n",
        },
        .{
            .language = .zig,
            .text = "fn f(items: []const u8) void {\n" ++
                "    {\n        const x: u8 = 1;\n        assert(x <= 255);\n    }\n" ++
                "    {\n        const x: u32 = 1;\n        assert(x >= 0);\n    }\n" ++
                "    for (items) |x| assert(x >= 0);\n}\n",
        },
    };

    for (quiet) |case| try testing.expect_quiet(@This(), case.language, case.text);
    for (reported) |case| try expect_count(case.language, case.text, 2);
}

test "TIGER-1429 a length or limit the file declares is not the builtin" {
    const Case = struct { language: Language, text: []const u8 };

    const quiet = [_]Case{
        .{
            .language = .go,
            .text = "package main\n\nfunc f(items []int) {\n" ++
                "\tlen := func(values []int) int { return -1 }\n\tassert(len(items) >= 0)\n}\n",
        },
        .{
            .language = .go,
            .text = "package main\n\nimport \"example.com/math\"\n\n" ++
                "func f(x uint32) {\n\tassert(x <= math.MaxUint32)\n}\n",
        },
        .{
            .language = .odin,
            .text = "package main\n\n" ++
                "max :: proc(held: typeid) -> u32 { return 3 }\n\n" ++
                "f :: proc(x: u32) {\n\tassert(x <= max(u32))\n}\n",
        },
        .{ .language = .python, .text = "def f(items, len):\n    assert len(items) >= 0\n" },
        .{
            .language = .rust,
            .text = "struct Line { start: i64, end: i64 }\n" ++
                "impl Line {\n    fn len(&self) -> i64 { self.end - self.start }\n}\n" ++
                "fn f(line: Line, lines: &[Line]) {\n    assert!(line.len() >= 0);\n" ++
                "    assert!(lines[0].len() >= 0);\n}\n",
        },
        .{
            .language = .zig,
            .text = "const Line = struct {\n    len: i32,\n};\n\n" ++
                "fn f(line: Line) void {\n    assert(line.len >= 0);\n}\n",
        },
    };

    const reported = [_]Case{
        .{
            .language = .go,
            .text = "package main\n\nimport limits \"math\"\n\n" ++
                "func f(x uint32) {\n\tassert(x <= limits.MaxUint32)\n}\n",
        },
        .{
            .language = .rust,
            .text = "struct Line { start: i64, end: i64 }\n" ++
                "impl Line {\n    fn len(&self) -> i64 { self.end - self.start }\n}\n" ++
                "fn f(lines: &[Line]) {\n    assert!(lines.len() >= 0);\n}\n",
        },
        .{
            .language = .rust,
            .text = "struct Line { start: u32, end: u32 }\n" ++
                "impl Line {\n    fn len(&self) -> u32 { self.end - self.start }\n}\n" ++
                "fn f(line: Line) {\n    assert!(line.len() >= 0);\n" ++
                "    assert!(line.len() > u32::MAX);\n}\n",
        },
        .{
            .language = .zig,
            .text = "const Line = struct {\n    len: i32,\n};\n\n" ++
                "fn f(lines: []const Line) void {\n    assert(lines.len >= 0);\n}\n",
        },
    };

    for (quiet) |case| try testing.expect_quiet(@This(), case.language, case.text);
    for (reported) |case| try expect_count(case.language, case.text, 1);
}

test "value helpers and jest matchers with fixed literal arguments report" {
    const rust = "fn f() {\n    assert_eq!(1, 2);\n    assert_ne!(1, 2);\n}\n";

    const source_python =
        "def f(self):\n    self.assertEqual(1, 2)\n    self.assertNotEqual(1, 2)\n";

    const zig = "const std = @import(\"std\");\n\ntest \"a\" {\n" ++
        "    try std.testing.expectEqual(1, 2);\n" ++
        "    try std.testing.expectEqualStrings(\"a\", \"b\");\n}\n";

    const source_javascript = "import { strictEqual, notStrictEqual } from 'node:assert';\n\n" ++
        "test(\"a\", () => {\n    strictEqual(1, 2);\n    notStrictEqual(1, 2);\n" ++
        "    expect(true).toBeTruthy();\n    expect(1).toBeTruthy();\n" ++
        "    expect(0).toBeFalsy();\n    expect(false).toBeTruthy();\n" ++
        "    expect(true).toBe(false);\n});\n";

    try expect_naming_count(.rust, &.{ .named = "cannot hold", .source = rust }, 1);
    try expect_naming_count(.rust, &.{ .named = "cannot fail", .source = rust }, 1);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = source_python }, 1);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = source_python }, 1);
    try expect_naming_count(.zig, &.{ .named = "cannot hold", .source = zig }, 2);

    try expect_naming_count(
        .javascript,
        &.{ .named = "cannot fail", .source = source_javascript },
        4,
    );

    try expect_naming_count(
        .javascript,
        &.{ .named = "cannot hold", .source = source_javascript },
        3,
    );
}

test "python parsing equality helpers stay quiet on non-literal or malformed inputs" {
    const quiet = "def f(self, raw, markup):\n" ++
        "    self.assertJSONEqual(raw, raw)\n" ++
        "    self.assertHTMLEqual(markup, markup)\n" ++
        "    self.assertXMLEqual(raw, raw)\n" ++
        "    self.assertJSONEqual(\"{\", \"{\")\n";

    const reported = "def f(self):\n" ++
        "    self.assertHTMLEqual(\"<p></p>\", \"<p></p>\")\n" ++
        "    self.assertJSONEqual('{\"a\": 1}', '{\"a\": 1}')\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_naming_count(.python, &.{ .named = "compares a term", .source = reported }, 2);
    try expect_count(.python, reported, 2);
}

test "TIGER-1441 a python parsing helper compares itself only when the literal parses" {
    const quiet = "def f(self, raw):\n    self.assertXMLEqual(\"<a>&</a>\", \"<a>&</a>\")\n" ++
        "    self.assertXMLEqual(\"<a b=1/>\", \"<a b=1/>\")\n" ++
        "    self.assertXMLEqual(\"<1a/>\", \"<1a/>\")\n" ++
        "    self.assertHTMLEqual(\"</p>\", \"</p>\")\n" ++
        "    self.assertHTMLNotEqual(raw, self.raw)\n" ++
        "    self.assertJSONNotEqual(\"NaN\", \"NaN\")\n";

    const reported = "def f(self, raw):\n    self.assertHTMLEqual(\"<p>\", \"<p>\")\n" ++
        "    self.assertHTMLEqual(\"a < b\", \"a < b\")\n" ++
        "    self.assertHTMLEqual(\"<A></a>\", \"<A></a>\")\n" ++
        "    self.assertXMLEqual(\"<a/>\", \"<a/>\")\n" ++
        "    self.assertHTMLNotEqual(raw, raw)\n    self.assertXMLNotEqual(raw, raw)\n" ++
        "    self.assertJSONNotEqual(raw, raw)\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_naming_count(.python, &.{ .named = "compares a term", .source = reported }, 7);
    try expect_count(.python, reported, 7);
}

test "rust block and typescript cast wrappers peel in trivial assertions" {
    const rust = "fn f() {\n    assert!({ true });\n    assert!({ work(); true });\n}\n";

    const source_typescript = "function f() {\n" ++
        "    assert(true as boolean);\n" ++
        "    assert((true) satisfies boolean);\n" ++
        "    assert(<boolean>true);\n" ++
        "    assert(true!);\n}\n";

    try expect_naming_count(.rust, &.{ .named = "cannot fail", .source = rust }, 1);
    try expect_count(.rust, rust, 1);

    try expect_naming_count(
        .typescript,
        &.{ .named = "cannot fail", .source = source_typescript },
        4,
    );

    try expect_count(.typescript, source_typescript, 4);
}

test "fixed failing helpers stay quiet inside python with raises and javascript toThrow" {
    const source_python =
        "import unittest\nimport pytest\nfrom pandas import _testing as tm\n\n\n" ++
        "def test_raises():\n    with pytest.raises(AssertionError):\n" ++
        "        tm.assert_almost_equal(1, 2)\n\n\n" ++
        "def test_plain():\n    tm.assert_almost_equal(1, 2)\n\n\n" ++
        "class Case(unittest.TestCase):\n    def test_message(self):\n" ++
        "        with self.assertRaises(AssertionError):\n" ++
        "            self.assertEqual(0, 1)\n\n" ++
        "    def test_custom(self):\n" ++
        "        with self.assertRaisesMessage(AssertionError, \"x\"):\n" ++
        "            self.assertURLEqual(\"http://a/?x=1\", \"https://a/?x=2\")\n";

    const source_javascript = "const assert = require(\"node:assert\");\n\n" ++
        "test(\"throws\", () => {\n" ++
        "    expect(() => assert.strictEqual(1, 2)).toThrow();\n" ++
        "    assert.throws(() => assert.strictEqual(1, 2));\n" ++
        "    expect(() => assert.strictEqual(1, 2)).not.toThrow();\n});\n";

    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = source_python }, 1);
    try expect_count(.python, source_python, 1);

    try expect_naming_count(
        .javascript,
        &.{ .named = "cannot hold", .source = source_javascript },
        1,
    );

    try expect_count(.javascript, source_javascript, 1);
}

test "TIGER-1434 strict script helpers tell null from undefined and the two zeros apart" {
    const node = "const assert = require(\"node:assert\");\n\ntest(\"a\", () => {\n" ++
        "    assert.strictEqual(null, undefined);\n    assert.strictEqual(-0, 0);\n" ++
        "    assert.deepStrictEqual(null, undefined);\n    expect(0).toBe(-0);\n" ++
        "    assert.notStrictEqual(null, undefined);\n" ++
        "    expect(null).not.toBe(undefined);\n    assert.equal(null, undefined);\n" ++
        "    assert.equal(-0, 0);\n    expect(-0).toBeFalsy();\n});\n";

    const chai = "import { assert } from \"chai\";\n\nassert.strictEqual(-0, 0);\n" ++
        "assert.notStrictEqual(0, -0);\n";

    try expect_naming_count(.javascript, &.{ .named = "cannot hold", .source = node }, 4);
    try expect_naming_count(.javascript, &.{ .named = "cannot fail", .source = node }, 5);
    try testing.expect_quiet(@This(), .javascript, chai);
}

test "TIGER-1665 a python helper that forwards its two parameters is evaluated" {
    const function = "def assert_deep_equal(left, right):\n    assert_equal(left, right)\n\n\n" ++
        "def test():\n    assert_deep_equal(1, 2)\n";

    const module = "def assert_deep_equal(left, right):\n" ++
        "    np.testing.assert_equal(left, right)\n    return None\n\n\n" ++
        "def test():\n    assert_deep_equal(1, 2)\n";

    const method = "class Case(TestCase):\n    def assertMyEqual(self, first, second):\n" ++
        "        self.assertEqual(first, second, \"m\")\n\n" ++
        "    def test(self):\n        self.assertMyEqual(1, 2)\n";

    for ([_][]const u8{ function, module, method }) |source| {
        try expect_naming_count(.python, &.{ .named = "cannot hold", .source = source }, 1);
        try expect_count(.python, source, 1);
    }
}

test "TIGER-1780 a helper with a tolerance or a normal form is not plain equality" {
    const python = "def f(self):\n    self.assertAlmostEqual(1, 2, delta=5)\n" ++
        "    self.assertAlmostEqual(1, 2, -1)\n    self.assertCountEqual(\"ab\", \"ba\")\n" ++
        "    self.assertURLEqual(\"/a?x=1&y=2\", \"/a?y=2&x=1\")\n" ++
        "    assert_almost_equal(1, 2, decimal=-1)\n" ++
        "    assert_almost_equal(1000000, 1000001)\n" ++
        "    self.assertNotAlmostEqual(1, 2, delta=5)\n";

    const node = "assert.deepEqual(1, \"1\");\nassert.notDeepEqual(1, \"1\");\n";

    const reported = "def f(self):\n    self.assertAlmostEqual(1, 2)\n" ++
        "    self.assertNotAlmostEqual(1, 2)\n    self.assertAlmostEqual(value, value)\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .javascript, node);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = reported }, 1);
    try expect_naming_count(.python, &.{ .named = "cannot fail", .source = reported }, 1);
    try expect_naming_count(.python, &.{ .named = "compares a term", .source = reported }, 1);
}

test "TIGER-1842 rejects, chai throw and the snapshot matchers expect the failure" {
    const quiet = "const assert = require(\"node:assert\");\n\ntest(\"a\", async () => {\n" ++
        "    await assert.rejects(async () => assert.strictEqual(1, 2));\n" ++
        "    expect(() => assert.strictEqual(1, 2)).to.throw();\n" ++
        "    expect(() => assert.strictEqual(1, 2)).to.throws();\n" ++
        "    expect(() => assert.strictEqual(1, 2)).toThrowErrorMatchingSnapshot();\n" ++
        "    expect(() => assert.strictEqual(1, 2)).toThrowErrorMatchingInlineSnapshot(`x`);\n" ++
        "});\n";

    const reported = "test(\"a\", () => {\n" ++
        "    expect(() => assert.strictEqual(1, 2)).not.toThrow();\n" ++
        "    expect(() => assert.strictEqual(1, 2)).to.not.throw();\n" ++
        "    expect(() => assert.strictEqual(1, 2)).not.to.throw();\n" ++
        "    expect(() => assert.strictEqual(1, 2)).to.not.throws();\n" ++
        "    assert.doesNotThrow(() => assert.strictEqual(1, 2));\n});\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try expect_naming_count(.javascript, &.{ .named = "cannot hold", .source = reported }, 5);
    try expect_count(.javascript, reported, 5);
}

test "file-defined equality helpers whose parameters are inputs stay quiet" {
    const py_quiet = "class SafeStringTest:\n" ++
        "    def assertRenderEqual(self, tpl, expected, **context):\n" ++
        "        context = Context(context)\n" ++
        "        tpl = Template(tpl)\n" ++
        "        self.assertEqual(tpl.render(context), expected)\n\n" ++
        "    def test_mark_safe(self):\n" ++
        "        self.assertRenderEqual(\"{{ s }}\", \"a&b\", s=1)\n\n" ++
        "def assert_isin_equal(a, b):\n" ++
        "    x = isin(a, b)\n" ++
        "    y = isin_slow(a, b)\n" ++
        "    assert_array_equal(x, y)\n\n" ++
        "def test_isin(f):\n" ++
        "    assert_isin_equal(5, 6)\n" ++
        "    assert_isin_equal(f, f)\n";

    const py_reported = "def assert_same_equal(a, b):\n" ++
        "    assert a == b\n\n" ++
        "def test_same():\n" ++
        "    assert_same_equal(1, 2)\n";

    try testing.expect_quiet(@This(), .python, py_quiet);
    try expect_naming_count(.python, &.{ .named = "cannot hold", .source = py_reported }, 1);
    try expect_count(.python, py_reported, 1);
}

test "TIGER-1861 a zig term is judged by the type its declaration leads to" {
    const source =
        \\const Real = f32;
        \\const Inner = struct { side: f64, id: usize };
        \\const Point = struct { x: Real, n: u32, inner: Inner };
        \\const LOW: Real = 1.5;
        \\const COUNT: u32 = 3;
        \\
        \\fn make() Point {
        \\    return undefined;
        \\}
        \\
        \\fn fields(p: Point, q: *const Point, items: []const Point) void {
        \\    assert(p.x == p.x);
        \\    assert(p.n == p.n);
        \\    assert(q.inner.side == q.inner.side);
        \\    assert(q.inner.id == q.inner.id);
        \\    for (items, 0..) |item, index| {
        \\        assert(item.x == item.x);
        \\        assert(item.n == item.n);
        \\        assert(index == index);
        \\    }
        \\    const made = make();
        \\    assert(made.x == made.x);
        \\    assert(made.n == made.n);
        \\}
        \\
        \\fn names(rows: []const []const f32, held: ?f32, whole: ?u32) void {
        \\    assert(LOW == LOW);
        \\    assert(COUNT == COUNT);
        \\    for (rows) |row| {
        \\        assert(row[0] == row[0]);
        \\        assert(row.len == row.len);
        \\    }
        \\    if (held) |value| assert(value == value);
        \\    if (whole) |value| assert(value == value);
        \\    const ratio = @as(f32, 1);
        \\    const count: u32 = @intFromFloat(ratio);
        \\    assert(ratio == ratio);
        \\    assert(count == count);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 13, 12 },
        .{ 15, 12 },
        .{ 18, 16 },
        .{ 19, 16 },
        .{ 23, 12 },
        .{ 28, 12 },
        .{ 31, 16 },
        .{ 34, 31 },
        .{ 38, 12 },
    });
}

test "TIGER-1861 a rust term is judged by the type its declaration leads to" {
    const fields =
        \\type Real = f32;
        \\struct Inner(f64, usize);
        \\struct Point { x: Real, n: u32, inner: Inner }
        \\const COUNT: u32 = 3;
        \\
        \\impl Point {
        \\    const HIGH: Real = 2.5;
        \\    fn half(&self) -> Real { self.x / 2.0 }
        \\    fn id(&self) -> u32 { self.n }
        \\    fn run(&self) {
        \\        assert!(self.x == self.x);
        \\        assert!(self.n == self.n);
        \\        assert!(self.inner.0 == self.inner.0);
        \\        assert!(self.inner.1 == self.inner.1);
        \\        let half = self.half();
        \\        let id = self.id();
        \\        assert!(half == half);
        \\        assert!(id == id);
        \\        assert!(Self::HIGH == Self::HIGH);
        \\        assert!(COUNT == COUNT);
        \\    }
        \\}
        \\
    ;

    const patterns =
        \\enum Shape { Round(f32), Flat { side: f64, id: u32 } }
        \\
        \\fn matched(shape: &Shape, held: Option<f32>, whole: Option<u32>) {
        \\    match shape {
        \\        Shape::Round(radius) => assert!(radius == radius),
        \\        Shape::Flat { side, id } => {
        \\            assert!(side == side);
        \\            assert!(id == id);
        \\        }
        \\    }
        \\    if let Some(value) = held {
        \\        assert!(value == value);
        \\    }
        \\    if let Some(value) = whole {
        \\        assert!(value == value);
        \\    }
        \\}
        \\
        \\fn listed((x, n): (f32, u32), items: &[(u32, f64)]) {
        \\    assert!(x == x);
        \\    assert!(n == n);
        \\    for (index, (id, side)) in items.iter().enumerate() {
        \\        assert!(index == index);
        \\        assert!(id == id);
        \\        assert!(side == side);
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, fields, &.{
        .{ 12, 17 },
        .{ 14, 17 },
        .{ 18, 17 },
        .{ 20, 17 },
    });

    try testing.expect_anchors(@This(), .rust, patterns, &.{
        .{ 8, 21 },
        .{ 15, 17 },
        .{ 21, 13 },
        .{ 23, 17 },
        .{ 24, 17 },
    });
}

test "TIGER-1861 a go term is judged by the type its declaration leads to" {
    const source =
        \\package p
        \\
        \\type Real float32
        \\type Inner struct {
        \\    a, b float64
        \\    id   int
        \\}
        \\type Point struct {
        \\    x     Real
        \\    n     int
        \\    inner Inner
        \\}
        \\
        \\const low Real = 1.5
        \\
        \\var count = 3
        \\
        \\func pair() (float64, int) {
        \\    return 1, 2
        \\}
        \\
        \\func f(p *Point, items []Point, rows map[string]float64, held any) {
        \\    assert(p.x == p.x)
        \\    assert(p.n == p.n)
        \\    assert(p.inner.b == p.inner.b)
        \\    assert(p.inner.id == p.inner.id)
        \\    assert(low == low)
        \\    assert(count == count)
        \\    for i, item := range items {
        \\        assert(i == i)
        \\        assert(item.x == item.x)
        \\        assert(item.n == item.n)
        \\    }
        \\    for key, value := range rows {
        \\        assert(key == key)
        \\        assert(value == value)
        \\    }
        \\    ratio, n := pair()
        \\    assert(ratio == ratio)
        \\    assert(n == n)
        \\    switch v := held.(type) {
        \\    case float64:
        \\        assert(v == v)
        \\    case int:
        \\        assert(v == v)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 24, 12 },
        .{ 26, 12 },
        .{ 28, 12 },
        .{ 30, 16 },
        .{ 32, 16 },
        .{ 35, 16 },
        .{ 40, 12 },
        .{ 45, 16 },
    });
}

test "TIGER-1861 an odin term is judged by the type its declaration leads to" {
    const source =
        \\package p
        \\
        \\Real :: distinct f32
        \\Inner :: struct { a, b: f64, id: int }
        \\Point :: struct { x: Real, n: int, using inner: Inner }
        \\LOW: f64 : 1.5
        \\COUNT: int : 3
        \\
        \\pair :: proc() -> (ratio: f64, n: int) {
        \\    return 1, 2
        \\}
        \\
        \\fields :: proc(p: ^Point, items: []Point, rows: map[string]f64) {
        \\    assert(p.x == p.x)
        \\    assert(p.n == p.n)
        \\    assert(p.inner.b == p.inner.b)
        \\    assert(p.inner.id == p.inner.id)
        \\    assert(LOW == LOW)
        \\    assert(COUNT == COUNT)
        \\    for &item, i in items {
        \\        assert(i == i)
        \\        assert(item.x == item.x)
        \\        assert(item.n == item.n)
        \\    }
        \\    for key, value in rows {
        \\        assert(key == key)
        \\        assert(value == value)
        \\    }
        \\}
        \\
        \\names :: proc(held: Maybe(f32), whole: Maybe(int), shape: union { f64, int }) {
        \\    ratio, n := pair()
        \\    assert(ratio == ratio)
        \\    assert(n == n)
        \\    value := held.? or_else 1
        \\    count := whole.? or_else 1
        \\    assert(value == value)
        \\    assert(count == count)
        \\    switch v in shape {
        \\    case f64:
        \\        assert(v == v)
        \\    case int:
        \\        assert(v == v)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 15, 12 },
        .{ 17, 12 },
        .{ 19, 12 },
        .{ 21, 16 },
        .{ 23, 16 },
        .{ 26, 16 },
        .{ 34, 12 },
        .{ 38, 12 },
        .{ 43, 16 },
    });
}

test "TIGER-1861 a script term is judged by the type or value its declaration leads to" {
    const typed =
        \\type Real = number;
        \\interface Inner { side: Real; name: string }
        \\interface Point { x?: Real; name: string; inner: Inner }
        \\
        \\class Shape {
        \\    level: Real = 1.5;
        \\    title = "t";
        \\    run(): void {
        \\        assert(this.level === this.level);
        \\        assert(this.title === this.title);
        \\    }
        \\}
        \\
        \\function pair(): [string, number] {
        \\    return ["k", 1.5];
        \\}
        \\
        \\function f(p: Point, items: Point[], rows: Map<string, Real>, { inner }: Point): void {
        \\    assert(p.x === p.x);
        \\    assert(p.name === p.name);
        \\    assert(inner.side === inner.side);
        \\    assert(inner.name === inner.name);
        \\    for (const item of items) {
        \\        assert(item.inner.side === item.inner.side);
        \\        assert(item.name === item.name);
        \\    }
        \\    for (const [key, value] of rows) {
        \\        assert(key === key);
        \\        assert(value === value);
        \\    }
        \\    const [name, ratio] = pair();
        \\    assert(name === name);
        \\    assert(ratio === ratio);
        \\    let late;
        \\    late = ratio;
        \\    assert(late === late);
        \\}
        \\
    ;

    const untyped =
        \\class Shape {
        \\    level = 1.5;
        \\    title = "t";
        \\    run() {
        \\        assert(this.level === this.level);
        \\        assert(this.title === this.title);
        \\        assert(this.late === this.late);
        \\    }
        \\}
        \\
        \\function f() {
        \\    const held = { x: 1.5, name: "n", rows: ["r", 2.5] };
        \\    assert(held.x === held.x);
        \\    assert(held.name === held.name);
        \\    assert(held.rows[0] === held.rows[0]);
        \\    assert(held.rows[1] === held.rows[1]);
        \\    assert(held.rows.length === held.rows.length);
        \\    const { x, name } = held;
        \\    assert(x === x);
        \\    assert(name === name);
        \\    const list = [];
        \\    list.push(x);
        \\    assert(list[0] === list[0]);
        \\    const count = parseInt("3", 10);
        \\    assert(count === count);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, typed, &.{
        .{ 10, 16 },
        .{ 20, 12 },
        .{ 22, 12 },
        .{ 25, 16 },
        .{ 28, 16 },
        .{ 32, 12 },
    });

    try testing.expect_anchors(@This(), .javascript, untyped, &.{
        .{ 6, 16 },
        .{ 14, 12 },
        .{ 15, 12 },
        .{ 17, 12 },
        .{ 20, 12 },
    });
}

test "TIGER-1861 a python term is judged by the annotation its declaration leads to" {
    const source =
        \\from dataclasses import dataclass
        \\
        \\
        \\@dataclass
        \\class Point:
        \\    x: float
        \\    n: int
        \\
        \\
        \\def f(p: "Point", rows: dict[str, float], pairs: list[tuple[int, float]]):
        \\    x, n = p.x, p.n
        \\    assert x == x
        \\    for key, value in rows.items():
        \\        assert key == key
        \\        assert value == value
        \\    for index, (whole, ratio) in enumerate(pairs):
        \\        assert index == index
        \\        assert whole == whole
        \\        assert ratio == ratio
        \\    counts = [whole for whole, _ in pairs]
        \\    for count in counts:
        \\        assert count == count
        \\    match p:
        \\        case Point(x=side, n=total):
        \\            assert side == side
        \\            assert total == total
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 14, 16 },
        .{ 17, 16 },
        .{ 18, 16 },
        .{ 22, 16 },
        .{ 26, 20 },
    });
}

test "TIGER-1861 the nearest declaration of a name decides, and every store of it counts" {
    const shadowed =
        \\fn f(x: f64, n: u32) {
        \\    assert!(x == x);
        \\    {
        \\        let x = n;
        \\        assert!(x == x);
        \\    }
        \\    assert!(x == x);
        \\    let n = f64::from(n);
        \\    assert!(n == n);
        \\    let late;
        \\    late = x;
        \\    assert!(late == late);
        \\    let add = |x: u32| assert!(x == x);
        \\    add(1);
        \\}
        \\
    ;

    const blocks =
        \\package p
        \\
        \\func f(x float64, n int) {
        \\    if n := x; n > 0 {
        \\        assert(n == n)
        \\    }
        \\    assert(n == n)
        \\    {
        \\        x := 3
        \\        assert(x == x)
        \\    }
        \\    assert(x == x)
        \\}
        \\
    ;

    const again =
        \\def f(n: int, x: float):
        \\    held = n
        \\    kept = n
        \\    assert held == held
        \\    assert kept == kept
        \\    if n:
        \\        held = x
        \\    assert held == held
        \\
    ;

    const moved =
        \\function f(count: number, name: string) {
        \\    let held = name;
        \\    assert(held === held);
        \\    let mixed: unknown = name;
        \\    let late = 0 as string | number;
        \\    late = count;
        \\    assert(mixed === mixed);
        \\    assert(late === late);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, shadowed, &.{ .{ 5, 17 }, .{ 13, 32 } });
    try testing.expect_anchors(@This(), .go, blocks, &.{ .{ 7, 12 }, .{ 10, 16 } });
    try testing.expect_anchors(@This(), .python, again, &.{.{ 5, 12 }});
    try testing.expect_anchors(@This(), .typescript, moved, &.{.{ 3, 12 }});
}

test "TIGER-1861 an assertion in another rust macro reads the names that macro leaves alone" {
    const nested =
        \\fn run(x: f64, n: u32, held: Option<f32>) {
        \\    select! {
        \\        value = read() => { assert!(value == value); assert!(x == x); assert!(n == n); }
        \\        _ = other() => { assert!(x == x); assert!(n == n); }
        \\    }
        \\    matches!(held, Some(value) if { assert!(value == value); true });
        \\    outer::run!(inner!(assert!(x == x)), inner!(assert!(n == n)));
        \\    run!({ let n = 1.5; assert!(n == n); });
        \\    run!(|n: f32| assert!(n == n));
        \\    quote!(assert!(#n == #n));
        \\    run!({ assert!(1 == 1); });
        \\    std::assert!(x == x);
        \\    std::assert!(n == n);
        \\}
        \\
    ;

    const defined =
        \\macro_rules! check {
        \\    ($x:expr) => {
        \\        let held = $x;
        \\        assert!($x == $x);
        \\        assert!(held == held);
        \\    };
        \\}
        \\
        \\proptest! {
        \\    #[test]
        \\    fn property(x in any::<f64>()) {
        \\        assert!(x == x);
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, nested, &.{
        .{ 3, 79 },
        .{ 4, 51 },
        .{ 7, 57 },
        .{ 11, 20 },
        .{ 13, 18 },
    });

    try testing.expect_quiet(@This(), .rust, defined);
}

fn rust_assertions(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(
        gpa,
        "struct Point { count: u32 }\n\n" ++
            "fn run(first: u32, held: &Point) {\n    let shared = first + 1;\n",
    );

    for (0..count) |index| {
        try source.print(gpa, "    let kept{d} = first;\n", .{index});
        try source.print(gpa, "    assert!(kept{d} == kept{d});\n", .{ index, index });
        try source.appendSlice(gpa, "    let again = first;\n    assert!(again == again);\n");
        try source.appendSlice(
            gpa,
            "    assert!(shared == shared);\n" ++
                "    assert!(held.count == held.count);\n",
        );
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

fn zig_assertions(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(
        gpa,
        "const Point = struct { count: u32 };\n\n" ++
            "fn run(first: u32, held: *const Point) void {\n    const shared = first + 1;\n",
    );

    for (0..count) |index| {
        try source.print(gpa, "    const kept{d} = first;\n", .{index});
        try source.print(gpa, "    assert(kept{d} == kept{d});\n", .{ index, index });
        try source.appendSlice(
            gpa,
            "    assert(shared == shared);\n" ++
                "    assert(held.count == held.count);\n",
        );
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

test "TIGER-1861 the assertions of one function take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS049",
        .count = 500,
        .language = .rust,
        .path = "assertions.rs",
        .source_of = rust_assertions,
    });

    try testing.expect_linear(&.{
        .code = "TS049",
        .count = 500,
        .language = .zig,
        .path = "assertions.zig",
        .source_of = zig_assertions,
    });
}

test "TIGER-1904 a private python float compared with itself checks for not a number" {
    const float =
        \\class A:
        \\    def run(self, count: int, ratio: float):
        \\        __held = count
        \\        assert __held == __held
        \\        if count:
        \\            __held = ratio
        \\        assert __held == __held
        \\
    ;

    const integer =
        \\class A:
        \\    def run(self, count: int):
        \\        __held = count
        \\        assert __held == __held
        \\
    ;

    try testing.expect_mangled_alike(@This(), float, 0);
    try testing.expect_mangled_alike(@This(), integer, 1);
}
