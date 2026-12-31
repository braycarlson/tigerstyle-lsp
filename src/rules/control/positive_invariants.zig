const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const words_module = @import("../../linter.zig").words;

const Marks = struct {
    colon: u32,
    question: u32,
};

const Term = enum {
    empty,
    literal,
    measure,
    other,

    fn after(term: Term, token: Token, text: []const u8) Term {
        assert(token.length == text.len);

        if (token.kind == .number) return if (term == .empty) .literal else .other;
        if (token.kind != .identifier) return term;

        assert(text.len > 0);

        return if (names_a_measure(text)) .measure else .other;
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Negations are not easy! State invariants positively. When working with " ++
                "lengths and indexes, this form is easy to get right (and understand) [...] " ++
                "This form is harder, and also goes against the grain of how `index` would " ++
                "typically be compared to `length`, for example, in a loop condition [...].\"",
        },
    },
    .code = "TS038",
    .default_on = true,
    .description = "A branch that negates its condition and carries an else reads backwards; " ++
        "the positive case belongs first.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "positive-invariants",
    .severity = .information,
    .summary = "State an invariant positively",
    .url = "",
};

const alternative_skip_max: u32 = 64;
const bound_words = [_][]const u8{ "limit", "max", "maximum", "min", "minimum" };
const capacity_words = [_][]const u8{ "cap", "capacity" };
const chain_keyword = "elif";
const comparison_words = [_][]const u8{ "in", "is", "not", "not_in" };
const comptime_word = "comptime";
const conversion_word = "as";
const extremum_calls = [_][]const u8{ "@max", "@min", "max", "min" };
const identity_word = "is";
const measure_words = [_][]const u8{ "cap", "capacity", "count", "len", "length", "size" };
const membership_word = "in";
const negated_membership_word = "not_in";
const sign_words = [_][]const u8{ "+", "-" };
const term_operators = [_][]const u8{ "%", "*", "+", "-", "/", "<<", ">>" };
const ternary_colon = ":";
const ternary_question = "?";

pub fn run(context: *const Context, sink: *Sink) void {
    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (!opens_a_condition(context, token)) continue;

        const condition = control.condition_of(context, index);
        if (condition.start >= condition.end) continue;

        const inner = unwrapped_condition(context, condition);
        if (inner.start >= inner.end) continue;

        const negation = negation_in(context, inner) orelse continue;

        assert(negation >= inner.start);
        assert(negation < inner.end);

        if (!branch_has_else(context, .{ .condition = condition, .keyword = index })) continue;
        if (control.compound_operator(context, inner) != null) continue;

        report(context, sink, negation);
    }

    var branches = context.views(.branch);

    for (0..branches.remaining) |_| {
        const branch = branches.next() orelse break;

        assert(branch.category() == .branch);

        ternary_report(context, sink, branch);
    }
}

fn opens_a_condition(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.is_keyword(.branch)) return true;
    if (!token.is_keyword(.branch_else)) return false;
    return std.mem.eql(u8, context.text(token), chain_keyword);
}

fn report(context: *const Context, sink: *Sink, negation: u32) void {
    assert(negation < context.tokens.len);

    sink.report(
        context.tokens[negation].span(),
        "the branch states its condition negatively and carries an else; swap the arms",
    );
}

fn ternary_report(context: *const Context, sink: *Sink, branch: View) void {
    assert(branch.category() == .branch);

    const marks = ternary_marks(context, branch) orelse return;
    const start = context.lexer_index_from(branch.span().offset);
    if (start >= marks.question) return;

    const condition: TokenRange = .{ .end = marks.question, .start = start };
    const inner = unwrapped_condition(context, condition);
    if (inner.start >= inner.end) return;

    const negation = negation_in(context, inner) orelse return;

    assert(negation >= inner.start);
    assert(negation < marks.question);
    assert(marks.question < marks.colon);

    if (alternative_continues_a_chain(context, marks.colon)) return;
    if (control.compound_operator(context, inner) != null) return;

    report(context, sink, negation);
}

fn ternary_marks(context: *const Context, branch: View) ?Marks {
    assert(branch.category() == .branch);

    if (!is_a_ternary(branch)) return null;

    var question: ?u32 = null;
    var positions = branch.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const text = context.front_text(position);
        const offset = context.front_token(position).offset;

        if (std.mem.eql(u8, text, ternary_question)) {
            question = context.lexer_index_at(offset) orelse return null;

            continue;
        }

        if (!std.mem.eql(u8, text, ternary_colon)) continue;

        const held = question orelse return null;
        const colon = context.lexer_index_at(offset) orelse return null;

        assert(held < colon);

        return .{ .colon = colon, .question = held };
    }

    return null;
}

fn is_a_ternary(branch: View) bool {
    assert(branch.category() == .branch);

    return switch (branch) {
        .javascript => |held| held.kind() == .ternary_expression,
        .odin => |held| held.kind() == .ternary_expression,
        .go, .python, .rust, .zig => false,
    };
}

fn unwrapped_condition(context: *const Context, condition: TokenRange) TokenRange {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var start = condition.start;
    var end = condition.end;

    for (0..alternative_skip_max) |_| {
        start = stream.significant_next(
            context.tokens,
            .{ .from = start, .until = end },
        ) orelse end;

        end = significant_end(context.tokens, .{ .end = end, .start = start });

        if (start >= end) break;

        if (is_comptime_prefix(context, context.tokens[start])) {
            start += 1;

            continue;
        }

        if (start + 2 > end) break;
        if (!context.tokens[start].is_punctuation(.paren_open)) break;

        const partner = context.pairs.partner_of(start) orelse break;
        if (partner != end - 1) break;

        start += 1;
        end -= 1;
    }

    assert(start >= condition.start);
    assert(end <= condition.end);

    return .{ .end = end, .start = start };
}

fn is_comptime_prefix(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return false;
    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), comptime_word);
}

fn negation_in(context: *const Context, condition: TokenRange) ?u32 {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[condition.start..condition.end], condition.start..) |token, position| {
        const offset: u32 = @intCast(position);

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.is_punctuation(.bang)) {
            if (negates(context, condition, offset)) {
                assert(!invokes_a_macro(context, offset));

                return offset;
            }

            continue;
        }

        if (inverts(context, condition, offset)) {
            assert(token.kind != .identifier);

            return offset;
        }
    }

    return null;
}

fn negates(context: *const Context, condition: TokenRange, offset: u32) bool {
    assert(offset >= condition.start);
    assert(offset < condition.end);

    if (invokes_a_macro(context, offset)) return false;
    if (offset == condition.start) return true;
    return negates_membership(context, .{ .end = condition.end, .index = offset });
}

fn inverts(context: *const Context, condition: TokenRange, offset: u32) bool {
    assert(offset >= condition.start);
    assert(offset < condition.end);

    const token = context.tokens[offset];

    switch (token.kind) {
        .keyword => |keyword| {
            if (keyword != .other) return false;
            return std.mem.eql(u8, context.text(token), negated_membership_word);
        },
        .punctuation => |punctuation| switch (punctuation) {
            .not_equal => return true,
            .greater_equal => return inverts_greater_equal(context, condition, offset),
            .less_equal => return inverts_less_equal(context, condition, offset),
            else => return false,
        },
        else => return false,
    }
}

fn inverts_greater_equal(context: *const Context, condition: TokenRange, operator: u32) bool {
    assert(operator >= condition.start);
    assert(operator < condition.end);

    return inverts_order(context, .{
        .greater = operand_before(context, condition, operator),
        .smaller = operand_after(context, condition, operator),
    });
}

fn inverts_less_equal(context: *const Context, condition: TokenRange, operator: u32) bool {
    assert(operator >= condition.start);
    assert(operator < condition.end);

    return inverts_order(context, .{
        .greater = operand_after(context, condition, operator),
        .smaller = operand_before(context, condition, operator),
    });
}

fn inverts_order(
    context: *const Context,
    sides: struct { greater: TokenRange, smaller: TokenRange },
) bool {
    assert(sides.greater.start <= sides.greater.end);
    assert(sides.smaller.start <= sides.smaller.end);

    if (!operand_names_a_measure(context, sides.smaller)) return false;
    if (operand_names_a_bound(context, sides.greater)) return false;
    if (!operand_is_a_length(context, sides.greater)) return true;
    if (operand_names_a_limit(context, sides.greater)) return false;
    return operand_names_a_limit(context, sides.smaller);
}

fn operand_before(context: *const Context, condition: TokenRange, operator: u32) TokenRange {
    assert(operator >= condition.start);
    assert(operator < condition.end);

    var depth: u32 = 0;
    var start = condition.start;

    for (0..operator - condition.start) |step| {
        const cursor = operator - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (is_comparison_operator(context, token)) {
            start = cursor + 1;

            break;
        }
    }

    assert(start >= condition.start);
    assert(start <= operator);

    return .{ .end = operator, .start = start };
}

fn operand_after(context: *const Context, condition: TokenRange, operator: u32) TokenRange {
    assert(operator >= condition.start);
    assert(operator < condition.end);

    const first = operator + 1;
    var depth: u32 = 0;
    var end = condition.end;

    for (context.tokens[first..condition.end], first..) |token, cursor| {
        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (is_comparison_operator(context, token)) {
            end = @intCast(cursor);

            break;
        }
    }

    assert(end >= first);
    assert(end <= condition.end);

    return .{ .end = end, .start = first };
}

fn is_comparison_operator(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    return switch (token.kind) {
        .keyword => |keyword| keyword == .other and
            scan.word_in(&comparison_words, context.text(token)),
        .punctuation => |punctuation| switch (punctuation) {
            .equal,
            .greater,
            .greater_equal,
            .less,
            .less_equal,
            .not_equal,
            => true,
            else => false,
        },
        else => false,
    };
}

fn peeled_operand(context: *const Context, side: TokenRange) TokenRange {
    assert(side.start <= side.end);
    assert(side.end <= context.tokens.len);

    var start = side.start;
    var end = side.end;

    for (0..alternative_skip_max) |_| {
        start = stream.significant_next(
            context.tokens,
            .{ .from = start, .until = end },
        ) orelse end;

        end = significant_end(context.tokens, .{ .end = end, .start = start });

        if (start + 2 > end) break;
        if (!context.tokens[start].is_punctuation(.paren_open)) break;

        const partner = context.pairs.partner_of(start) orelse break;
        if (partner != end - 1) break;

        start += 1;
        end -= 1;
    }

    assert(start >= side.start);
    assert(end <= side.end);

    return .{ .end = end, .start = start };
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

fn operand_names_a_measure(context: *const Context, side: TokenRange) bool {
    assert(side.start <= side.end);
    assert(side.end <= context.tokens.len);

    const inner = peeled_operand(context, side);
    var depth: u32 = 0;

    for (context.tokens[inner.start..inner.end]) |token| {
        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (names_a_measure(context.text(token))) return true;
    }

    return false;
}

fn operand_names_a_bound(context: *const Context, side: TokenRange) bool {
    assert(side.start <= side.end);
    assert(side.end <= context.tokens.len);

    const inner = peeled_operand(context, side);
    if (inner.start >= inner.end) return false;
    if (is_numeric_literal(context, inner)) return true;

    var depth: u32 = 0;

    for (context.tokens[inner.start..inner.end], inner.start..) |token, position| {
        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (is_bound_word_at(context, @intCast(position))) return true;
    }

    return false;
}

fn is_bound_word_at(context: *const Context, cursor: u32) bool {
    assert(cursor < context.tokens.len);
    assert(context.tokens[cursor].kind == .identifier);

    const name = context.text(context.tokens[cursor]);
    if (!names_a_bound(name)) return false;
    if (!scan.word_in(&extremum_calls, name)) return true;

    const open = context.significant_after(cursor) orelse return true;
    if (!context.tokens[open].is_punctuation(.paren_open)) return true;

    const close = context.pairs.partner_of(open) orelse return true;
    if (context.significant_after(open) == close) return true;

    if (context.front.language == .rust) {
        if (cursor > 0) {
            if (context.tokens[cursor - 1].is_punctuation(.dot)) return false;
        }
    }

    return arguments_bound(context, .{ .end = close, .start = open + 1 });
}

fn arguments_bound(context: *const Context, arguments: TokenRange) bool {
    assert(arguments.start <= arguments.end);
    assert(arguments.end < context.tokens.len);

    var bounded = false;
    var depth: u32 = 0;

    for (context.tokens[arguments.start..arguments.end], arguments.start..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            if (token.is_punctuation(.comma)) {
                if (!bounded) return false;

                bounded = false;

                continue;
            }
        }

        if (token.kind == .identifier) {
            const name = context.text(token);

            if (names_a_measure(name)) bounded = true;

            if (names_a_bound(name)) {
                if (!scan.word_in(&extremum_calls, name)) bounded = true;
            }
        }

        if (token.kind != .number) continue;
        if (depth > 0) continue;

        bounded = bounded or argument_is_a_literal(context, arguments, @intCast(position));
    }

    return bounded;
}

fn argument_is_a_literal(context: *const Context, arguments: TokenRange, number: u32) bool {
    assert(arguments.start <= number);
    assert(number < arguments.end);

    const after = context.significant_after(number) orelse return false;
    const ends = after == arguments.end or context.tokens[after].is_punctuation(.comma);
    if (!ends) return false;

    var before = context.significant_before(number) orelse return false;
    if (before < arguments.start) return true;

    if (scan.word_in(&sign_words, context.text(context.tokens[before]))) {
        before = context.significant_before(before) orelse return false;
    }

    if (before < arguments.start) return true;
    return context.tokens[before].is_punctuation(.comma);
}

fn operand_is_a_length(context: *const Context, side: TokenRange) bool {
    assert(side.start <= side.end);
    assert(side.end <= context.tokens.len);

    const inner = peeled_operand(context, side);
    var closing: Term = .empty;
    var converted = false;
    var depth: u32 = 0;
    var measured = false;

    for (context.tokens[inner.start..inner.end]) |token| {
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            const text = context.text(token);

            if (scan.word_in(&term_operators, text)) {
                if (closing == .other) return false;
                if (closing == .measure) measured = true;

                closing = .empty;
                converted = false;
            } else if (converted) {
                assert(closing != .empty);
            } else {
                const converts = closing != .empty and std.mem.eql(u8, text, conversion_word);

                if (converts) {
                    converted = true;
                } else {
                    closing = closing.after(token, text);
                }
            }
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return switch (closing) {
        .empty, .other => false,
        .literal => measured,
        .measure => true,
    };
}

fn operand_names_a_limit(context: *const Context, side: TokenRange) bool {
    assert(side.start <= side.end);
    assert(side.end <= context.tokens.len);

    if (operand_names_a_bound(context, side)) return true;

    const inner = peeled_operand(context, side);
    var depth: u32 = 0;

    for (context.tokens[inner.start..inner.end]) |token| {
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .identifier) {
                if (names_a_word_of(context.text(token), &capacity_words)) return true;
            }
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return false;
}

fn is_numeric_literal(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const first = context.tokens[range.start];
    if (range.start + 1 == range.end) return first.kind == .number;
    if (range.start + 2 != range.end) return false;
    if (!scan.word_in(&sign_words, context.text(first))) return false;
    return context.tokens[range.start + 1].kind == .number;
}

fn names_a_bound(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    return names_a_word_of(name, &bound_words);
}

fn names_a_word_of(name: []const u8, words: []const []const u8) bool {
    assert(name.len > 0);
    assert(words.len > 0);

    const bare = bare_name(name);
    if (bare.len == 0) return false;

    var parts = words_module.word_parts(bare);

    for (0..bare.len) |_| {
        const part = parts.next() orelse return false;

        assert(part.len > 0);

        for (words) |word| {
            if (std.ascii.eqlIgnoreCase(part, word)) return true;
        }
    }

    return false;
}

fn names_a_measure(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    return names_a_word_of(name, &measure_words);
}

fn bare_name(name: []const u8) []const u8 {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (name[0] == '@') return name[1..];
    if (name[0] == '#') return name[1..];
    return name;
}

fn invokes_a_macro(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.conventions.macros_invoke_with_bang) return false;
    if (index == 0) return false;

    assert(index > 0);

    const before = context.tokens[index - 1];
    if (before.kind != .identifier) return false;
    return before.end() == context.tokens[index].offset;
}

fn negates_membership(context: *const Context, options: struct { end: u32, index: u32 }) bool {
    assert(options.index < options.end);
    assert(options.end <= context.tokens.len);

    if (options.index > 0) {
        if (names_a_word(context, options.index - 1, identity_word)) return true;
    }

    if (options.index + 1 >= options.end) return false;
    return names_a_word(context, options.index + 1, membership_word);
}

fn names_a_word(context: *const Context, index: u32, word: []const u8) bool {
    assert(index < context.tokens.len);
    assert(word.len > 0);

    const token = context.tokens[index];
    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), word);
}

fn branch_has_else(
    context: *const Context,
    options: struct { condition: TokenRange, keyword: u32 },
) bool {
    assert(options.keyword < options.condition.start);
    assert(options.condition.end <= context.tokens.len);

    const keyword = context.tokens[options.keyword];

    const found = if (context.view_at(.branch, keyword.offset)) |branch|
        else_owned(context, .{ .branch = branch, .keyword = options.keyword })
    else
        else_closing(context, .{ .condition = options.condition, .keyword = options.keyword });

    const alternative = found orelse return false;

    assert(alternative > options.keyword);
    assert(context.tokens[alternative].is_keyword(.branch_else));

    return !alternative_continues_a_chain(context, alternative);
}

fn else_owned(context: *const Context, options: struct { branch: View, keyword: u32 }) ?u32 {
    assert(options.branch.category() == .branch);
    assert(options.keyword < context.tokens.len);

    var positions = options.branch.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const token = context.front_token(position);
        if (!token.is_keyword(.branch_else)) continue;

        const index = context.lexer_index_at(token.offset) orelse continue;
        if (index > options.keyword) return index;
    }

    var children = options.branch.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        assert(child.index() > options.branch.index());

        if (!holds_an_alternative(child)) continue;
        if (else_opening(context, child)) |found| return found;
    }

    return null;
}

fn holds_an_alternative(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view.category()) {
        .block, .branch => true,
        else => false,
    };
}

fn else_opening(context: *const Context, view: View) ?u32 {
    assert(view.index() < view.node_count());

    var positions = view.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse return null;
        const token = context.front_token(position);
        if (!Token.is_significant(token.kind)) continue;
        if (!token.is_keyword(.branch_else)) return null;
        return context.lexer_index_at(token.offset);
    }

    return null;
}

fn else_closing(
    context: *const Context,
    options: struct { condition: TokenRange, keyword: u32 },
) ?u32 {
    assert(options.keyword < options.condition.start);
    assert(options.condition.start < options.condition.end);
    assert(options.condition.end <= context.tokens.len);

    var cursor = options.condition.end;

    for (0..alternative_skip_max) |_| {
        const next = control.significant_after(context, cursor) orelse return null;
        const token = context.tokens[next];

        if (token.is_keyword(.branch_else)) {
            assert(next > options.keyword);

            return next;
        }

        if (!token.is_punctuation(.paren_close)) return null;

        const open = context.pairs.open_of(next) orelse return null;
        if (open <= options.keyword) return null;

        cursor = next + 1;
    }

    return null;
}

fn alternative_continues_a_chain(context: *const Context, marker: u32) bool {
    assert(marker < context.tokens.len);

    const enclosing = innermost_branch(context, context.tokens[marker].offset);
    var cursor = marker;
    var parent_close: ?u32 = null;

    for (0..alternative_skip_max) |_| {
        const next = context.significant_after(cursor) orelse return false;
        const token = context.tokens[next];

        assert(next > cursor);

        if (token.is_keyword(.branch)) return true;

        if (continues_conditional(context, enclosing, token.offset)) |inner| {
            return fills_group(context, inner, parent_close);
        }

        if (!token.is_punctuation(.paren_open)) return false;

        const close = context.pairs.partner_of(next) orelse return false;

        if (!group_fills_alternative(context, close, .{
            .enclosing = enclosing,
            .parent_close = parent_close,
        })) return false;

        parent_close = close;
        cursor = next;
    }

    return false;
}

fn continues_conditional(context: *const Context, enclosing: ?View, offset: u32) ?View {
    assert(enclosing == null or enclosing.?.span().end() <= context.source.len);
    assert(offset <= context.source.len);

    const outer = enclosing orelse return null;
    if (!is_a_conditional(outer)) return null;

    const inner = context.view_at(.branch, offset) orelse return null;
    return if (is_a_conditional(inner)) inner else null;
}

fn fills_group(context: *const Context, inner: View, parent_close: ?u32) bool {
    assert(inner.category() == .branch);
    assert(inner.span().end() <= context.source.len);

    const close = parent_close orelse return true;
    const end = context.lexer_index_from(inner.span().end());

    for (context.tokens[end..], end..) |token, index| {
        if (Token.is_significant(token.kind)) return index == close;
    }

    return false;
}

fn is_a_conditional(branch: View) bool {
    assert(branch.category() == .branch);
    assert(branch.index() < branch.node_count());

    return switch (branch) {
        .javascript => |held| held.kind() == .ternary_expression,
        .odin => |held| held.kind() == .ternary_expression,
        .python => |held| held.kind() == .if_exp,
        .go, .rust, .zig => false,
    };
}

fn innermost_branch(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    return context.front.enclosing(.branch, offset);
}

fn group_fills_alternative(
    context: *const Context,
    close: u32,
    bounds: struct { enclosing: ?View, parent_close: ?u32 },
) bool {
    assert(close < context.tokens.len);
    assert(context.tokens[close].closes_a_group());
    if (bounds.enclosing) |enclosing| assert(enclosing.category() == .branch);
    if (bounds.parent_close) |outer| assert(outer > close);

    const after = context.significant_after(close);
    if (bounds.parent_close) |outer| return after == outer;

    const branch = bounds.enclosing orelse return true;
    const next = after orelse return true;
    const token = context.tokens[next];

    if (token.offset >= branch.span().end()) return true;
    return token.is_punctuation(.semicolon);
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

test "TIGER-576 a tuple, a generator, or a sequence that opens with a conditional is no chain" {
    const tuple = "def f(ready, short, head, tail, rest):\n" ++
        "    return 1 if not ready else (head if short else tail, rest)\n";

    const generator = "def f(ready, short, head, tail, rows):\n" ++
        "    return 1 if not ready else (head if short else tail for row in rows)\n";

    const sequence = "function f(ready, short, head, tail, rest) {\n" ++
        "    return !ready ? 1 : (short ? head : tail, rest);\n}\n";

    const chain = "def f(ready, short, head, tail):\n" ++
        "    return 1 if not ready else ((  # Why.\n        head if short else tail\n    ))\n";

    try testing.expect_anchors(@This(), .python, tuple, &.{.{ 2, 17 }});
    try testing.expect_anchors(@This(), .python, generator, &.{.{ 2, 17 }});
    try testing.expect_anchors(@This(), .javascript, sequence, &.{.{ 2, 12 }});
    try testing.expect_quiet(@This(), .python, chain);
}

test "two lengths rank as peers unless one is a limit" {
    const quiet = [_]struct { Language, []const u8 }{
        .{ .rust, "fn f() {\n    if x.len() <= y.len() {\n        a();\n    } else { b(); }\n}\n" },
        .{ .rust, "fn f() {\n    if old_size >= size {\n        a();\n    } else { b(); }\n}\n" },
        .{ .zig, "fn f() void {\n    if (a.len <= g(b).len) {\n        c();\n    } else d();\n}" },
        .{ .rust, "fn f() {\n    if len <= MAX_LEN {\n        a();\n    } else { b(); }\n}\n" },
        .{ .rust, "fn f() {\n    if len <= max_len {\n        a();\n    } else { b(); }\n}\n" },
        .{ .zig, "fn f() void {\n    if (bytes.len >= step) {\n        c();\n    } else d();\n}" },
        .{ .zig, "fn f() void {\n    if (a.len >= b.count) {\n        c();\n    } else d();\n}" },
        .{ .zig, "fn f() void {\n    if (b.count <= a.len) {\n        c();\n    } else d();\n}" },
        .{ .zig, "fn f() void {\n    if (a.len >= step_size) {\n        c();\n    } else d();\n}" },
        .{ .zig, "fn f() void {\n    if (a.len - 1 >= size) {\n        c();\n    } else d();\n}" },
        .{ .rust, "fn f() {\n    if a.len() as u8 >= len {\n        b();\n    } else { b(); }\n}" },
        .{ .rust, "fn f() {\n    if x.capacity() >= len {\n        a();\n    } else { b(); }\n}" },
        .{ .rust, "fn f() {\n    if old_capacity >= cap {\n        a();\n    } else { b(); }\n}" },
    };

    const judged = [_]struct { Language, []const u8 }{
        .{ .rust, "fn f() {\n    if len >= MAX_LEN {\n        a();\n    } else { b(); }\n}\n" },
        .{ .rust, "fn f() {\n    if len >= max_len {\n        a();\n    } else { b(); }\n}\n" },
        .{ .rust, "fn f() {\n    if len >= x.capacity() {\n        a();\n    } else { b(); }\n}" },
        .{ .zig, "fn f() void {\n    if (index >= a.len) {\n        c();\n    } else d();\n}\n" },
        .{ .zig, "fn f() void {\n    if (a.len <= index) {\n        c();\n    } else d();\n}\n" },
        .{ .rust, "fn f() {\n    if x.capacity() <= len {\n        a();\n    } else { b(); }\n}" },
        .{ .rust, "fn f() {\n    if MAX_LEN <= len {\n        a();\n    } else { b(); }\n}\n" },
        .{ .zig, "fn f() void {\n    if (at + size >= a.len) {\n        c();\n    } else d();\n}" },
        .{ .zig, "fn f() void {\n    if (a.len <= at + size) {\n        c();\n    } else d();\n}" },
    };

    for (quiet) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }

    for (judged) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "an elif link is not a terminal else" {
    const source = "def f(first, second):\n    if not first:\n        g()\n" ++
        "elif not second:\n        h()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python elif that negates its condition before a terminal else is reported" {
    const source = "def f(a, b):\n    if a:\n        g()\n    elif not b:\n        h()\n" ++
        "    else:\n        k()\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 4, 10 }});
}

test "a negated branch with a terminal else is reported" {
    const source = "def f(first):\n    if not first:\n        g()\n    else:\n        h()\n";

    try expect_count(.python, source, 1);
}

test "a negated condition with an else is reported" {
    const source = "fn f() {\n    if !ready {\n        wait();\n    } else {\n" ++
        "work();\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a negated guard is quiet" {
    const source = "fn f() {\n    if !ready {\n        return;\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a bound comparison on the right is positive" {
    const count_limit = "fn f(count: u32, limit: u32) u32 {\n    if (count <= limit) {\n" ++
        "        return 1;\n    } else {\n        return 2;\n    }\n}\n";

    const count_max = "fn f(count: u32, count_max: u32) u32 {\n    if (count <= count_max) {\n" ++
        "        return 1;\n    } else {\n        return 2;\n    }\n}\n";

    const end_length = "fn f(end: usize, bytes: []const u8) u32 {\n    if (end <= bytes.len) {\n" ++
        "        return 1;\n    } else {\n        return 2;\n    }\n}\n";

    const plain = "fn f(a: u32, b: u32) u32 {\n    if (a <= b) {\n        return 1;\n    } " ++
        "else {\n        return 2;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, count_limit);
    try testing.expect_quiet(@This(), .zig, count_max);
    try testing.expect_quiet(@This(), .zig, end_length);
    try testing.expect_quiet(@This(), .zig, plain);
}

test "an inverted comparison with an else is reported" {
    const source = "fn f(index: u32, length: u32) void {\n    if (index >= length) {\n" ++
        "work();\n    } else {\n        rest();\n    }\n}\n";

    try expect_count(.zig, source, 1);
}

test "an inequality with an else is reported" {
    const source = "fn f(a: u32, b: u32) {\n    if a != b {\n        work();\n    } else {\n" ++
        "rest();\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a negated group outside rust is a negation" {
    const source = "package main\n\nfunc f(a bool) {\n\tif !(a) {\n\t\twork()\n\t} else {\n" ++
        "\t\trest()\n\t}\n}\n";

    try expect_count(.go, source, 1);
}

test "a rust macro call in a condition is not a negation" {
    const source = "fn f() {\n    if matches!(x, Some(_)) {\n        work();\n    } else {\n" ++
        "rest();\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a python negated membership with an else is reported" {
    const source = "def f(a, b):\n    if a not in b:\n        work()\n    else:\n        rest()" ++
        "\n    if a is not b:\n        work()\n    else:\n        rest()\n";

    try expect_count(.python, source, 2);
}

test "a macro assert is not a negation" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    assert!(ready);\n}\n");
}

test "a positive condition is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    if index < length {\n    }\n}\n");
}

test "a zig negated branch with braceless arms is reported" {
    const statement = "fn work() void {}\n\nfn other() void {}\n\nfn f(a: bool) void {\n" ++
        "    if (!a) work() else other();\n}\n";

    const expression = "fn g(a: u32, b: u32, x: u32, y: u32) u32 {\n" ++
        "    return if (a != b) x else y;\n}\n";

    const labelled = "fn h(a: u32, b: u32) u32 {\n    const v = if (a != b) blk: {\n" ++
        "        break :blk @as(u32, 1);\n    } else 2;\n    return v;\n}\n";

    try testing.expect_anchors(@This(), .zig, statement, &.{.{ 6, 9 }});
    try testing.expect_anchors(@This(), .zig, expression, &.{.{ 2, 18 }});
    try testing.expect_anchors(@This(), .zig, labelled, &.{.{ 2, 21 }});
}

test "a zig braceless chain or guard is quiet" {
    const chain = "fn k(a: bool, b: bool) u32 {\n    return if (!a) 1 else if (b) 2 else 3;\n}\n";

    const guard = "fn work() void {}\n\nfn m(a: bool) void {\n    if (!a) return;\n" ++
        "    work();\n}\n";

    const captured = "fn k(a: anyerror!u32, b: bool) u32 {\n" ++
        "    return if (a) |v| v else |err| if (err != " ++
        "error.A) 1 else if (b) 2 else 3;\n}\n";

    try testing.expect_quiet(@This(), .zig, chain);
    try testing.expect_quiet(@This(), .zig, guard);
    try testing.expect_quiet(@This(), .zig, captured);
}

test "a javascript negated branch with braceless arms is reported" {
    const source = "function f(a) {\n    if (!a) work();\n    else other();\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 2, 9 }});
}

test "a python negated conditional expression is reported" {
    const source = "def f(a, b):\n    x = 1 if not a else 2\n    z = 1 if a != b else 2\n" ++
        "    return x + z\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 2, 14 }, .{ 3, 16 } });
}

test "a python conditional expression chain or positive test is quiet" {
    const source = "def f(a, b):\n    x = 1 if not a else 2 if b else 3\n" ++
        "    y = 1 if not a else (2 if b else 3)\n    z = 1 if a else 2\n    return x + y + z\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a javascript negated ternary is reported" {
    const source = "function f(a, b) {\n    const x = !a ? 1 : 2;\n" ++
        "    const z = a !== b ? 1 : 2;\n    return x + z;\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{ .{ 2, 15 }, .{ 3, 17 } });
    try testing.expect_anchors(@This(), .typescript, source, &.{ .{ 2, 15 }, .{ 3, 17 } });
}

test "an odin negated conditional expression is reported" {
    const ternary = "package p\n\nf :: proc(a: bool) -> int {\n    x := !a ? 1 : 2\n" ++
        "    return x\n}\n";

    const keyword = "package p\n\nf :: proc(a: bool) -> int {\n    y := 1 if !a else 2\n" ++
        "    return y\n}\n";

    try testing.expect_anchors(@This(), .odin, ternary, &.{.{ 4, 10 }});
    try testing.expect_anchors(@This(), .odin, keyword, &.{.{ 4, 15 }});
}

test "a javascript ternary chain or positive ternary is quiet" {
    const source = "function f(a, b) {\n    const x = !a ? 1 : b ? 2 : 3;\n" ++
        "    const y = a ? 1 : 2;\n    return x + y;\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "an odin conditional expression chain is quiet" {
    const source = "package p\n\nf :: proc(a: bool, b: bool) -> int {\n" ++
        "    x := !a ? 1 : b ? 2 : 3\n    y := 1 if !a else 2 if b else 3\n" ++
        "    return x + y\n}\n";

    try testing.expect_quiet(@This(), .odin, source);
}

test "a python range check or nested measure is positive" {
    const source = "def f(index, items, size, best, totals, count):\n" ++
        "    if 0 <= index < len(items):\n        return 1\n    else:\n        return 2\n" ++
        "    if score(size) <= best:\n        return 1\n    else:\n        return 2\n" ++
        "    if totals[count] <= best:\n        return 1\n    else:\n        return 2\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a parenthesized negated condition is reported" {
    const python = "def f(a, b):\n    if (not a):\n        return 1\n    else:\n" ++
        "        return 2\n    if (a != b):\n        return 1\n    else:\n        return 2\n";

    const zig = "fn f(a: bool, b: u32, c: u32) u32 {\n    if ((!a)) {\n        return 1;\n" ++
        "    } else {\n        return 2;\n    }\n    if ((b != c)) {\n        return 1;\n" ++
        "    } else {\n        return 2;\n    }\n}\n";

    try expect_count(.python, python, 2);
    try expect_count(.zig, zig, 2);
}

test "a zig camelCase length comparison is reported" {
    const source = "fn f(index: usize, itemsLen: usize, buffer: anytype) u32 {\n" ++
        "    if (index >= buffer.unusedCapacityLength()) {\n        return 1;\n" ++
        "    } else {\n        return 2;\n    }\n    if (index >= itemsLen) {\n" ++
        "        return 1;\n    } else {\n        return 2;\n    }\n}\n";

    try expect_count(.zig, source, 2);
}

test "a conditional alternative inside a larger expression is not a chain" {
    const python = "def f(ready, short, first, head, tail, rest):\n" ++
        "    a = first if not ready else (head if short else tail) + rest\n" ++
        "    b = first if not ready else (head if short else tail).strip()\n" ++
        "    c = first if not ready else (head if short else tail)[0]\n" ++
        "    d = first if not ready else ((head if short else tail) + rest)\n" ++
        "    return a, b, c, d\n";

    const zig = "fn f(ready: bool, short: bool, first: u32, head: u32, tail: u32, rest: u32) " ++
        "u32 {\n    return if (!ready) first else (if (short) head else tail) + rest;\n}\n";

    try expect_count(.python, python, 4);
    try expect_count(.zig, zig, 1);
}

test "a python conditional expression with a parenthesized negated condition is reported" {
    const reported = [_][]const u8{
        "def f(first, second):\n    return first if (first is not None) else second\n",
        "def f(ready):\n    return 1 if (not ready) else 2\n",
        "def f(a, b):\n    held = 1 if (a != b) else 2\n    return held\n",
        "def f(a, b):\n    return len(1 if (a != b) else 2)\n",
        "def f(ready):\n    return 1 if ((not ready)) else 2\n",
    };

    const quiet = [_][]const u8{
        "def f(first, second):\n    return first if (first is None) else second\n",
        "def f(ready):\n    return 1 if (ready) else 2\n",
        "def f(ready, other):\n    return 1 if (not ready) else (2 if other else 3)\n",
        "def f(x, ys, z):\n    return x if any(y for y in ys if (not y)) else z\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a zig negation behind comptime with an else is reported" {
    const branch = "fn work() void {}\n\nfn other() void {}\n\nfn f(comptime a: bool) void {\n" ++
        "    if (comptime !a) {\n        work();\n    } else {\n        other();\n    }\n}\n";

    const grouped = "fn work() void {}\n\nfn other() void {}\n\nfn f(comptime a: bool) void {\n" ++
        "    if (comptime (!a)) {\n        work();\n    } else {\n        other();\n    }\n}\n";

    const expression = "fn f(comptime a: bool) u32 {\n    return if (comptime !a) 1 else 2;\n}\n";

    const wrapped = "fn f(comptime a: bool, comptime b: u32) u32 {\n" ++
        "    if ((comptime !a)) {\n        return 1;\n    } else {\n        return 2;\n    }\n" ++
        "    if (comptime (b != 3)) {\n        return 1;\n    } else {\n" ++
        "        return 2;\n    }\n}\n";

    const quiet = "fn work() void {}\n\nfn other() void {}\n\n" ++
        "fn f(comptime a: bool, comptime b: bool) u32 {\n" ++
        "    if (comptime a) {\n        work();\n    } else {\n        other();\n    }\n" ++
        "    if (comptime !a) return 1;\n" ++
        "    if (comptime !a and b) {\n        work();\n    } else {\n        other();\n    }\n" ++
        "    if (comptime (!a and b)) {\n        work();\n    } else {\n" ++
        "        other();\n    }\n" ++
        "    return if (comptime !a) 1 else if (comptime b) 2 else 3;\n}\n";

    const python = "def f(comptime):\n    if comptime:\n        return 1\n    else:\n" ++
        "        return 2\n";

    try testing.expect_anchors(@This(), .zig, branch, &.{.{ 6, 18 }});
    try testing.expect_anchors(@This(), .zig, grouped, &.{.{ 6, 19 }});
    try testing.expect_anchors(@This(), .zig, expression, &.{.{ 2, 25 }});
    try expect_count(.zig, wrapped, 2);
    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_quiet(@This(), .python, python);
}

test "a zig builtin sizeOf comparison is reported when inverted" {
    const reported = [_][]const u8{
        "fn f(buffered: usize) u32 {\n    if (buffered >= @sizeOf(u64)) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
        "fn f(buffered: usize) u32 {\n    if (@sizeOf(u64) <= buffered) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
        "fn f(buffered: usize) u32 {\n    if (buffered >= @bitSizeOf(u64)) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
    };

    const quiet = [_][]const u8{
        "fn f(buffered: usize) u32 {\n    if (buffered < @sizeOf(u64)) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
        "fn f(buffered: usize) u32 {\n    if (buffered <= @sizeOf(u64)) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
        "fn f(buffered: usize) u32 {\n    if (@sizeOf(u64) >= buffered) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
        "fn f(size: usize, limit: usize) u32 {\n    if (size <= @max(limit, 1)) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
        "fn f() u32 {\n    if (@sizeOf(u32) <= @sizeOf(u64)) {\n" ++
            "        return 1;\n    } else {\n        return 2;\n    }\n}\n",
    };

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }
}

test "a javascript parenthesized negated ternary is reported" {
    const reported = "function f(a, b) {\n    const t1 = (!a) ? 1 : 2;\n" ++
        "    const t2 = (a !== b) ? 1 : 2;\n    const t3 = ((!a)) ? 1 : 2;\n" ++
        "    return t1 + t2 + t3;\n}\n";

    const quiet = "function f(a, b) {\n    const t1 = (!a && b) ? 1 : 2;\n" ++
        "    const t2 = (!a) ? 1 : b ? 2 : 3;\n    return t1 + t2;\n}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 17 },
        .{ 3, 19 },
        .{ 4, 18 },
    });
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 2, 17 },
        .{ 3, 19 },
        .{ 4, 18 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "a javascript ternary inside an else body does not chain the if" {
    const reported = "function f(a, b) {\n    if (!a) { x(); } else b ? c() : d();\n" ++
        "    if (!a) { x(); } else (b ? c() : d());\n}\n";

    const quiet = "function f(a, b) {\n    if (!a) { x(); } else if (b) { c(); }\n}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{ .{ 2, 9 }, .{ 3, 9 } });
    try testing.expect_anchors(@This(), .typescript, reported, &.{ .{ 2, 9 }, .{ 3, 9 } });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "a javascript private measure or bound name is read past its hash" {
    const reported = "class Box {\n    #size = 0;\n    #length = 0;\n    #count = 0;\n" ++
        "    #capacity = 0;\n    check(i) {\n" ++
        "        if (i >= this.#size) { a(); } else { b(); }\n" ++
        "        if (this.#length <= i) { a(); } else { b(); }\n" ++
        "        if (this.#count >= this.#capacity) { a(); } else { b(); }\n    }\n}\n";

    const quiet = "class Box {\n    #size = 0;\n    #limit = 10;\n    check(other) {\n" ++
        "        if (this.#size <= this.#limit) { a(); } else { b(); }\n" ++
        "        if (this.#size <= other.#size) { a(); } else { b(); }\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 7, 15 },
        .{ 8, 26 },
        .{ 9, 25 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "a comment between javascript if and its condition still reports positive invariants" {
    const source = "function f(a) {\n    if /* c */ (!a) work(); else rest();\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 2, 17 }});
    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 2, 17 }});
}

test "a bound or literal on the left of greater-or-equal is positive" {
    const zig_quiet = "fn f(items: []const u8, count_max: usize, limit: usize, " ++
        "element_count_max: usize, node_capacity: usize) u32 {\n" ++
        "    const a: u32 = if (count_max >= items.len) 1 else 2;\n" ++
        "    const b: u32 = if (limit >= items.len) 1 else 2;\n" ++
        "    const c: u32 = if (16 >= items.len) 1 else 2;\n" ++
        "    const d: u32 = if (element_count_max >= node_capacity + 1) 1 else 2;\n" ++
        "    return a + b + c + d;\n}\n";

    const python_quiet = "def f(size_max, items):\n" ++
        "    if size_max >= len(items):\n        return 1\n    else:\n        return 2\n";

    const zig_reported = "fn f(items: []const u8, index: usize, len: usize, max_len: usize) " ++
        "u32 {\n    const a: u32 = if (index >= items.len) 1 else 2;\n" ++
        "    const b: u32 = if (len >= max_len) 1 else 2;\n    return a + b;\n}\n";

    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try testing.expect_quiet(@This(), .python, python_quiet);
    try expect_count(.zig, zig_reported, 2);
}

test "a go or odin if init statement does not hide a negated condition" {
    const go_reported = "package main\n\nfunc f(m map[string]int) int {\n" ++
        "\tif _, ok := m[\"k\"]; !ok {\n\t\treturn 1\n\t} else {\n\t\treturn 2\n\t}\n}\n";

    const go_quiet = "package main\n\nfunc f(a bool) int {\n" ++
        "\tif ok := !a; ok {\n\t\treturn 1\n\t} else {\n\t\treturn 2\n\t}\n}\n";

    const odin_reported = "package main\n\nf :: proc(m: map[string]int) -> int {\n" ++
        "\tif _, ok := m[\"k\"]; !ok {\n\t\treturn 1\n\t} else {\n\t\treturn 2\n\t}\n}\n";

    try testing.expect_anchors(@This(), .go, go_reported, &.{.{ 4, 22 }});
    try testing.expect_quiet(@This(), .go, go_quiet);
    try testing.expect_anchors(@This(), .odin, odin_reported, &.{.{ 4, 22 }});
}

test "TIGER-1693 a negated condition behind a brace in the init reports" {
    const go =
        \\package p
        \\
        \\func f(val any, a bool) int {
        \\    if ch, ok := val.(chan struct{}); !ok {
        \\        return 1
        \\    } else {
        \\        return len(ch)
        \\    }
        \\}
        \\
        \\func g(a bool) int {
        \\    if fn := func() bool { return !a }; fn() {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\f :: proc(a: bool) -> int {
        \\    if p := (Pair{a = 1}); !a {
        \\        return p.a
        \\    } else {
        \\        return 2
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go, &.{.{ 4, 39 }});
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 4, 28 }});
}

test "a maximum or minimum is a bound only when each of its arguments is" {
    const conditions = [_]struct { []const u8, u32 }{
        .{ "size <= @max(a, b)", 1 },
        .{ "@max(index, 1) >= items.len", 1 },
        .{ "items.len <= @max(index, 1)", 1 },
        .{ "@min(index, other) >= items.len", 1 },
        .{ "items.len <= @min(index + step, 64)", 1 },
        .{ "items.len <= @min(limit, 64)", 0 },
        .{ "@min(size_max, items.len) >= items.len", 0 },
        .{ "items.len <= @max(@min(limit, a), -1)", 0 },
        .{ "items.len <= size_max(index)", 0 },
    };

    for (conditions) |held| {
        var buffer: [128]u8 = undefined;

        const source = try std.mem.print(
            &buffer,
            "fn f() u32 {{\n    return if ({s}) 1 else 2;\n}}\n",
            .{held[0]},
        );

        try expect_count(.zig, source, held[1]);
    }

    const go = "package p\n\nfunc f() {\n    if as.size >= size {\n        a()\n    } else {\n" ++
        "        b()\n    }\n}\n";

    const python = "def f(index, items, limit):\n" ++
        "    a = 1 if len(items) <= max(index, 1) else 2\n" ++
        "    b = 1 if len(items) <= min(limit, 64) else 2\n    return a + b\n";

    const rust = "fn f() {\n    if x.len() <= at.max(1) {\n        a();\n    } else { b(); }\n" ++
        "    if x.len() <= limit.max(1) {\n        a();\n    } else { b(); }\n}\n";

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_anchors(@This(), .python, python, &.{.{ 2, 25 }});
    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 2, 16 }});
}
