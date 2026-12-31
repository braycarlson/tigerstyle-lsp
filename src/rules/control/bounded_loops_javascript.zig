const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const bounded_loops = @import("bounded_loops.zig");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const Language = scylla.Language;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const Arm = bounded_loops.Arm;
const ArmList = bounded_loops.ArmList;
const AssignSite = bounded_loops.AssignSite;
const BodyState = bounded_loops.BodyState;
const BoundKind = bounded_loops.BoundKind;
const ClockSide = bounded_loops.ClockSide;
const Loop = bounded_loops.Loop;
const Path = bounded_loops.Path;
const PathList = bounded_loops.PathList;
const PathSpan = bounded_loops.PathSpan;
const Relation = bounded_loops.Relation;
const Site = bounded_loops.Site;
const Step = bounded_loops.Step;
const Target = bounded_loops.Target;
const UnaryStep = bounded_loops.UnaryStep;

pub const ClockOptions = struct {
    callee: u32,
    close: u32,
    open: u32,
    start: u32,
};

pub const ShrinkingBoundOptions = struct {
    kind: BoundKind,
    left: TokenRange,
    relation: Relation,
    right: TokenRange,
    state: *const BodyState,
};

const PatternBounds = struct {
    close: u32,
    open: u32,
    saw_object: bool,
};

const SwitchClauseInfo = struct {
    exits_loop: bool,
    has_continue: bool,
    range: TokenRange,
    terminates_switch: bool,
};

const ContainerMethod = struct {
    dot: u32,
    name: []const u8,
    open: u32,
};

const arrow_mark = "=>";
const as_word = "as";
const await_word = "await";
const bigint_word = "bigint";
const cast_depth_max: u32 = 8;
const const_word = "const";
const date_word = "Date";
const falsy_identifiers = [_][]const u8{ "NaN", "false", "null", "undefined" };
const global_prefixes = [_][]const u8{ "globalThis", "window" };
const growing_methods = [_][]const u8{ "add", "fill", "push", "set", "unshift" };
const hrtime_word = "hrtime";
const iteration_words = [_][]const u8{ "in", "of" };
const label_depth_max: u32 = 8;
const minus_mark = "-";
const new_word = "new";
const now_word = "now";
const optional_chain_mark = "?.";
const pattern_depth_max: u32 = 16;
const performance_word = "performance";
const plus_mark = "+";
const process_word = "process";
const question_mark = "?";
const receiver_keywords = [_][]const u8{ "super", "this" };
const receiver_property_offset: u32 = 2;
const satisfies_word = "satisfies";
const short_circuit_marks = [_][]const u8{ "?", "??" };
const shrinking_methods = [_][]const u8{ "clear", "delete", "pop", "shift" };
const splice_word = "splice";
const step_operators = [_][]const u8{ "++", "--" };
const step_words = [_][]const u8{ "+", "-" };
const super_word = "super";
const this_word = "this";
const tilde_mark = "~";
const truthy_identifiers = [_][]const u8{ "Infinity", "true" };
const unary_signs = [_][]const u8{ "+", "-" };
const void_word = "void";
const while_word = "while";
const wrapped_scan_max: u32 = 32;

pub fn is_javascript(context: *const Context) bool {
    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    return context.front.language == .javascript or context.front.language == .typescript;
}

pub fn is_this(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (!is_javascript(context)) return false;
    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), this_word);
}

pub fn is_optional_chain(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (!is_javascript(context)) return false;
    if (token.kind != .punctuation) return false;
    return std.mem.eql(u8, context.text(token), optional_chain_mark);
}

pub fn is_member_dot(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    return bounded_loops.dots_only(context, token) or is_optional_chain(context, token);
}

pub fn is_non_null_bang(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    return context.front.language == .typescript and token.is_punctuation(.bang);
}

pub fn do_loop_view(context: *const Context, index: u32) ?View {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (!is_javascript(context)) return null;

    const token = context.tokens[index];
    if (!token.is_keyword(.loop)) return null;
    if (!std.mem.eql(u8, context.text(token), while_word)) return null;
    if (context.view_at(.loop, token.offset) != null) return null;

    const view = enclosing_loop(context, token.offset) orelse return null;
    if (view.javascript.kind() != .do_statement) return null;

    const body = view.child_first() orelse return null;
    if (body.span().end() > token.offset) return null;
    return view;
}

pub fn do_loop_anchor(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const view = do_loop_view(context, index) orelse return null;
    const do_index = context.lexer_index_at(view.span().offset) orelse return null;
    if (do_index >= index) return null;
    return do_index;
}

pub fn do_loop_body(context: *const Context, index: u32) ?TokenRange {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const do_index = do_loop_anchor(context, index) orelse return null;
    if (do_index + 1 >= index) return null;
    return bounded_loops.trimmed_range(context, .{ .end = index, .start = do_index + 1 });
}

fn enclosing_loop(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const slot = Enclosures.slot_of(.loop) orelse return null;

    return switch (context.enclosures.innermost(context.front, .{
        .offset = offset,
        .slot = slot,
    })) {
        .found => |position| context.view(position),
        .absent => null,
        .unordered => enclosing_loop_scan(context, offset),
    };
}

fn enclosing_loop_scan(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var found: ?View = null;

    for (context.front.nodes_of(.loop)) |position| {
        const view = context.view(position);
        const span = view.span();
        if (span.offset > offset) continue;
        if (offset >= span.end()) continue;

        if (found) |held| {
            if (span.offset >= held.span().offset) found = view;
        } else {
            found = view;
        }
    }

    return found;
}

pub fn unwrap_labeled_statement(view: View) View {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    var current = view;

    for (0..label_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (parent.javascript.kind() != .labeled_statement) break;

        current = parent;
    }

    return current;
}

pub fn condition_is_true(context: *const Context, condition: TokenRange) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var current = condition;
    var negated = false;

    for (0..bounded_loops.group_depth_max) |_| {
        current = peel_typescript_expression(context, current);
        if (current.start >= current.end) return false;
        if (!context.tokens[current.start].is_punctuation(.bang)) break;

        negated = !negated;
        current = bounded_loops.trimmed_range(context, .{
            .end = current.end,
            .start = current.start + 1,
        });
    }

    const truth = constant_truth(context, current) orelse
        bounded_loops.constant_comparison_truth(context, current) orelse return false;
    return if (negated) !truth else truth;
}

pub fn peel_typescript_expression(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = range;

    for (0..bounded_loops.group_depth_max) |_| {
        current = bounded_loops.unwrapped_parens(context, current);
        if (current.start >= current.end) return current;
        if (context.front.language != .typescript) return current;

        if (type_assertion_operand(context, current)) |operand| {
            current = bounded_loops.trimmed_range(context, .{
                .end = current.end,
                .start = operand,
            });

            continue;
        }

        const asserted_last = current.end > current.start + 1 and
            is_non_null_bang(context, context.tokens[current.end - 1]);

        if (asserted_last) {
            current = bounded_loops.trimmed_range(context, .{
                .end = current.end - 1,
                .start = current.start,
            });

            continue;
        }

        if (trailing_cast_start(context, current)) |cast_start| {
            current = bounded_loops.trimmed_range(context, .{
                .end = cast_start,
                .start = current.start,
            });

            continue;
        }

        return current;
    }

    return current;
}

fn trailing_cast_start(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);
    assert(context.front.language == .typescript);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, position| {
        const offset: u32 = @intCast(position);

        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (offset == range.start) continue;
        if (spans_whole_cast(context, range, offset)) return offset;
    }

    return null;
}

fn spans_whole_cast(context: *const Context, range: TokenRange, offset: u32) bool {
    assert(offset > range.start);
    assert(offset < range.end);

    const token = context.tokens[offset];
    const is_as = token.kind == .identifier and std.mem.eql(u8, context.text(token), as_word);

    if (!is_as) {
        const is_satisfies = token.is_keyword(.other) and
            std.mem.eql(u8, context.text(token), satisfies_word);

        if (!is_satisfies) return false;
    }

    const after = cast_suffix_end(context, .{
        .end = range.end,
        .start = offset,
    }) orelse return false;

    const tail = TokenRange{ .end = range.end, .start = after };
    if (bounded_loops.significant_in_range(context, tail) != null) return false;

    const next = bounded_loops.significant_in_range(context, .{
        .end = range.end,
        .start = offset + 1,
    }) orelse return false;

    const asserts_const = is_as and
        context.tokens[next].is_keyword(.constant) and
        std.mem.eql(u8, context.text(context.tokens[next]), const_word);

    if (asserts_const) {
        return true;
    }

    const type_view = context.view_at(.type, context.tokens[next].offset) orelse return false;
    const parent = type_view.parent() orelse return false;
    return parent.span().offset == context.tokens[range.start].offset;
}

pub fn plain_template_text(context: *const Context, range: TokenRange) ?[]const u8 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (!is_javascript(context)) return null;
    if (range.start + 2 > range.end) return null;

    const tokens = context.tokens;
    if (tokens[range.start].exact_kind(scylla.javascript.Kind) != .template_start) return null;
    if (tokens[range.end - 1].exact_kind(scylla.javascript.Kind) != .template_end) return null;

    for (tokens[range.start + 1 .. range.end - 1]) |token| {
        if (token.exact_kind(scylla.javascript.Kind) != .template_chars) return null;
    }

    return context.source[tokens[range.start].end()..tokens[range.end - 1].offset];
}

fn constant_truth(context: *const Context, range: TokenRange) ?bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return null;
    if (plain_template_text(context, range)) |inner| return inner.len > 0;

    const first = context.tokens[range.start];
    const second = bounded_loops.significant_in_range(context, .{
        .end = range.end,
        .start = range.start + 1,
    });

    if (second == null) return single_literal_truth(context, first);

    const next = second.?;

    if (first.is_keyword(.other)) {
        if (std.mem.eql(u8, context.text(first), void_word)) {
            if (plain_template_text(context, .{ .end = range.end, .start = next }) != null) {
                return false;
            }
        }
    }

    if (bounded_loops.significant_in_range(context, .{
        .end = range.end,
        .start = next + 1,
    }) != null) {
        return null;
    }

    return pair_literal_truth(context, &.{ .first = first, .second = context.tokens[next] });
}

fn single_literal_truth(context: *const Context, token: Token) ?bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const text = context.text(token);

    return switch (token.kind) {
        .identifier => if (scan.word_in(&truthy_identifiers, text))
            true
        else if (scan.word_in(&falsy_identifiers, text))
            false
        else
            null,
        .number => number_is_nonzero(text),
        .string => string_literal_truth(text),
        else => null,
    };
}

fn pair_literal_truth(
    context: *const Context,
    pair: *const struct { first: Token, second: Token },
) ?bool {
    assert(pair.first.end() <= context.source.len);
    assert(pair.second.end() <= context.source.len);

    if (pair.first.kind == .block_start) {
        if (pair.second.kind == .block_end) return true;
    }

    if (pair.first.is_punctuation(.bracket_open)) {
        if (pair.second.is_punctuation(.bracket_close)) return true;
    }

    const text_first = context.text(pair.first);
    const negative_number = pair.first.is_punctuation(.other) and pair.second.kind == .number;

    if (negative_number) {
        if (scan.word_in(&unary_signs, text_first)) {
            return number_is_nonzero(context.text(pair.second));
        }

        if (std.mem.eql(u8, text_first, tilde_mark)) {
            if (!number_is_nonzero(context.text(pair.second))) return true;
        }
    }

    if (pair.first.is_keyword(.other)) {
        if (std.mem.eql(u8, text_first, void_word)) {
            if (single_literal_truth(context, pair.second) != null) return false;
        }
    }

    return null;
}

fn string_literal_truth(text: []const u8) ?bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (text[0] == '/') return true;
    if (text.len < 2) return null;

    const quote = text[0];
    const quoted = quote == '"' or quote == '\'' or quote == '`';
    if (!quoted) return null;
    if (text[text.len - 1] != quote) return null;
    return text.len > 2;
}

pub fn number_is_nonzero(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var digits = text;
    if (digits[digits.len - 1] == 'n') digits = digits[0 .. digits.len - 1];

    const is_hex = digits.len >= 2 and digits[0] == '0' and
        (digits[1] == 'x' or digits[1] == 'X');

    const is_prefixed = is_hex or
        (digits.len >= 2 and digits[0] == '0' and
            (digits[1] == 'b' or digits[1] == 'B' or digits[1] == 'o' or digits[1] == 'O'));

    const body = if (is_prefixed) digits[2..] else digits;

    for (body) |byte| {
        const lower = std.ascii.toLower(byte);

        if (!is_hex) {
            if (lower == 'e') break;
        }

        if (byte >= '1') {
            if (byte <= '9') return true;
        }

        if (is_hex) {
            const is_letter = lower >= 'a' and lower <= 'f';
            if (is_letter) return true;
        }
    }

    return false;
}

pub fn opens_call_receiver(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (!is_javascript(context)) return false;
    if (token.kind == .string) return true;
    if (token.is_punctuation(.bracket_open)) return true;
    if (!token.is_keyword(.other)) return false;

    const text = context.text(token);
    if (std.mem.eql(u8, text, new_word)) return true;
    return scan.word_in(&receiver_keywords, text);
}

pub fn precedes_call_arguments(context: *const Context, open: u32) bool {
    assert(open > 0);
    assert(open < context.tokens.len);

    if (!is_javascript(context)) return false;

    const before = context.tokens[open - 1];
    if (is_optional_chain(context, before)) return true;

    if (before.is_keyword(.other)) {
        if (std.mem.eql(u8, context.text(before), super_word)) return true;
    }

    if (is_non_null_bang(context, before)) {
        if (open >= 2) return ends_operand_before_bang(context, open - 2);
    }

    const closes_a_cast = context.front.language == .typescript and
        before.is_punctuation(.greater) and
        before.length == 1;

    if (closes_a_cast) {
        return closes_type_arguments(context, open - 1);
    }

    return false;
}

pub fn continues_call_chain(context: *const Context, range: TokenRange, offset: u32) bool {
    assert(offset >= range.start);
    assert(offset < range.end);

    if (!is_javascript(context)) return false;

    const token = context.tokens[offset];

    if (offset == range.start) {
        if (token.kind == .string) return true;

        if (token.is_keyword(.other)) {
            const text = context.text(token);
            if (std.mem.eql(u8, text, new_word)) return true;
            if (scan.word_in(&receiver_keywords, text)) return true;
        }
    }

    if (offset == range.start) return false;
    if (is_optional_chain(context, token)) return true;

    if (is_non_null_bang(context, token)) {
        return ends_operand_before_bang(context, offset - 1);
    }

    return false;
}

pub fn type_arguments_end(context: *const Context, range: TokenRange, offset: u32) ?u32 {
    assert(offset >= range.start);
    assert(offset < range.end);

    if (context.front.language != .typescript) return null;

    const token = context.tokens[offset];
    if (!token.is_punctuation(.less)) return null;
    if (token.length != 1) return null;

    const view = context.view_at(.type, token.offset) orelse return null;
    if (view.javascript.kind() != .type_arguments) return null;

    const after = context.lexer_index_from(view.span().end());
    if (after <= offset) return null;
    if (after > range.end) return null;
    return after;
}

fn closes_type_arguments(context: *const Context, close_index: u32) bool {
    assert(close_index < context.tokens.len);
    assert(context.front.language == .typescript);

    const close_end = context.tokens[close_index].end();
    if (close_end == 0) return false;

    var held = context.front.enclosing(.type, close_end - 1);

    for (0..context.front.node_count()) |_| {
        const view = held orelse return false;
        if (view.span().end() > close_end) return false;
        if (view.javascript.kind() == .type_arguments) return true;

        held = view.ancestor_of(.type);
    }

    return false;
}

fn ends_operand_before_bang(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const token = context.tokens[index];
    if (token.kind == .identifier) return true;
    if (token.closes_a_group()) return true;

    if (token.is_keyword(.other)) {
        if (scan.word_in(&receiver_keywords, context.text(token))) return true;
    }

    return is_non_null_bang(context, token);
}

pub fn call_receiver_end(context: *const Context, peeled: TokenRange, open: u32) ?u32 {
    assert(open >= peeled.start);
    assert(open < peeled.end);

    if (open < peeled.start + 2) return null;

    var method_index = open - 1;

    const postfix = is_optional_chain(context, context.tokens[method_index]) or
        is_non_null_bang(context, context.tokens[method_index]);

    if (postfix) {
        if (method_index < peeled.start + 2) return null;

        method_index -= 1;
    }

    if (method_index < peeled.start + 2) return null;
    if (context.tokens[method_index].kind != .identifier) return null;
    if (!is_member_dot(context, context.tokens[method_index - 1])) return null;
    assert(method_index < open);

    return method_index - 1;
}

pub fn call_assignment_advance(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (!is_javascript(context)) return null;

    const parsed = read_path_span(context, range) orelse return null;
    const next = bounded_loops.significant_in_range(context, .{
        .end = range.end,
        .start = parsed.end,
    }) orelse return null;

    if (!context.tokens[next].is_punctuation(.assign)) return null;
    assert(next < range.end);

    return next + 1;
}

pub fn captured_in_condition(
    context: *const Context,
    condition: TokenRange,
    name: []const u8,
) bool {
    assert(condition.start <= condition.end);
    assert(name.len > 0);

    if (!is_javascript(context)) return false;

    var current = condition;

    for (0..bounded_loops.group_depth_max) |_| {
        current = bounded_loops.unwrapped_parens(context, current);
        if (current.start >= current.end) return false;
        if (!context.tokens[current.start].is_punctuation(.bang)) break;

        current = bounded_loops.trimmed_range(context, .{
            .end = current.end,
            .start = current.start + 1,
        });
    }

    if (current.start >= current.end) return false;

    const parsed = read_path_span(context, current) orelse return false;
    if (parsed.path.count != 1) return false;
    if (!std.mem.eql(u8, parsed.path.segments[0], name)) return false;

    const next = bounded_loops.significant_in_range(context, .{
        .end = current.end,
        .start = parsed.end,
    }) orelse return false;

    return context.tokens[next].is_punctuation(.assign);
}

pub fn iterates(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(is_javascript(context));

    if (control.significant_after(context, index + 1)) |after| {
        const next = context.tokens[after];

        if (next.is_keyword(.other)) {
            if (std.mem.eql(u8, context.text(next), await_word)) return true;
        }
    }

    if (control.clauses(context, index) != null) return false;

    const header = control.header_range(context, index);
    var depth: u32 = 0;
    var seen_binding = false;
    var after_dot = false;

    for (context.tokens[header.start..header.end]) |token| {
        if (control.opens_a_nesting(context, token)) {
            if (depth == 0) seen_binding = true;

            depth += 1;
            after_dot = false;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;
            after_dot = false;

            continue;
        }

        if (depth > 0) continue;
        if (!Token.is_significant(token.kind)) continue;

        const binds = seen_binding and !after_dot and token.is_keyword(.other);

        if (binds) {
            if (scan.word_in(&iteration_words, context.text(token))) return true;
        }

        seen_binding = true;
        after_dot = is_member_dot(context, token);
    }

    return false;
}

pub fn read_path_span(context: *const Context, range: TokenRange) ?PathSpan {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return null;

    var state = read_path_base(context, range) orelse return null;

    state.end = extend_path_members(
        context,
        &state.path,
        .{ .end = range.end, .start = state.end },
        true,
    );

    return state;
}

fn read_path_base(context: *const Context, range: TokenRange) ?PathSpan {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var start = range.start;

    for (0..cast_depth_max) |_| {
        if (start >= range.end) return null;

        if (type_assertion_operand(context, .{ .end = range.end, .start = start })) |operand| {
            start = operand;

            continue;
        }

        break;
    }

    if (start >= range.end) return null;

    const token = context.tokens[start];

    if (token.is_punctuation(.paren_open)) {
        return read_parenthesized_base(context, .{ .end = range.end, .start = start });
    }

    if (!is_path_root(context, start)) return null;

    var path: Path = .{ .count = 1, .segments = undefined };
    path.segments[0] = context.text(token);

    return .{ .end = start + 1, .path = path };
}

fn read_parenthesized_base(context: *const Context, range: TokenRange) ?PathSpan {
    assert(range.start < range.end);
    assert(context.tokens[range.start].is_punctuation(.paren_open));

    var groups: [bounded_loops.group_depth_max]TokenRange = undefined;
    var group_count: u32 = 0;
    var current = range;

    for (0..bounded_loops.group_depth_max) |_| {
        if (current.start >= current.end) return null;

        if (type_assertion_operand(context, current)) |operand| {
            current = bounded_loops.trimmed_range(context, .{
                .end = current.end,
                .start = operand,
            });

            continue;
        }

        if (!context.tokens[current.start].is_punctuation(.paren_open)) break;

        const close = context.pairs.partner_of(current.start) orelse return null;
        if (close >= current.end) return null;
        if (close <= current.start + 1) return null;
        if (group_count == groups.len) return null;

        groups[group_count] = .{ .end = current.end, .start = close };
        group_count += 1;
        current = bounded_loops.trimmed_range(context, .{
            .end = close,
            .start = current.start + 1,
        });
    }

    if (current.start >= current.end) return null;
    if (group_count == 0) return null;
    if (!is_path_root(context, current.start)) return null;

    var path: Path = .{ .count = 1, .segments = undefined };
    path.segments[0] = context.text(context.tokens[current.start]);

    return close_path_groups(context, &path, current, groups[0..group_count]);
}

fn close_path_groups(
    context: *const Context,
    path: *Path,
    innermost: TokenRange,
    groups: []const TokenRange,
) ?PathSpan {
    assert(groups.len > 0);
    assert(innermost.start < innermost.end);

    var end = innermost.start + 1;
    var limit = innermost.end;

    for (0..groups.len) |step| {
        end = extend_path_members(context, path, .{ .end = limit, .start = end }, true);

        const rest: TokenRange = .{ .end = limit, .start = end };
        if (bounded_loops.significant_in_range(context, rest) != null) return null;

        const group = groups[groups.len - 1 - step];

        assert(group.start < group.end);

        end = group.start + 1;
        limit = group.end;
    }

    return .{ .end = end, .path = path.* };
}

fn extend_path_members(
    context: *const Context,
    path: *Path,
    bounds: struct { end: u32, start: u32 },
    allow_casts: bool,
) u32 {
    assert(path.count > 0);
    assert(bounds.start <= bounds.end);

    var cursor = bounds.start;

    for (0..bounded_loops.chain_length_max) |_| {
        if (cursor >= bounds.end) break;

        const token = context.tokens[cursor];

        if (is_non_null_bang(context, token)) {
            cursor += 1;

            continue;
        }

        if (allow_casts) {
            if (cast_suffix_end(context, .{ .end = bounds.end, .start = cursor })) |after_cast| {
                cursor = after_cast;

                break;
            }
        }

        if (!is_member_dot(context, token)) break;
        if (cursor + 1 >= bounds.end) break;

        const next = context.tokens[cursor + 1];
        if (!bounded_loops.is_member_token(next)) break;
        if (path.count == bounded_loops.path_segment_count_max) break;

        path.segments[path.count] = context.text(next);
        path.count += 1;
        cursor += 2;
    }

    assert(cursor >= bounds.start);

    return cursor;
}

fn is_path_root(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const token = context.tokens[offset];
    if (is_this(context, token)) return true;
    if (token.kind != .identifier) return false;
    return !support.is_literal_constant(context.text(token));
}

pub fn type_assertion_operand(context: *const Context, bounds: TokenRange) ?u32 {
    assert(bounds.start < bounds.end);
    assert(bounds.end <= context.tokens.len);

    if (context.front.language != .typescript) return null;

    const token = context.tokens[bounds.start];
    if (!token.is_punctuation(.less)) return null;
    if (token.length != 1) return null;

    const type_arguments = context.view_at(.type, token.offset) orelse return null;
    if (type_arguments.javascript.kind() != .type_arguments) return null;

    const parent = type_arguments.parent() orelse return null;
    if (parent.javascript.kind() != .type_assertion) return null;

    const after = context.lexer_index_from(type_arguments.span().end());
    if (after <= bounds.start) return null;
    if (after >= bounds.end) return null;
    return bounded_loops.significant_in_range(context, .{ .end = bounds.end, .start = after });
}

pub fn cast_suffix_end(context: *const Context, bounds: TokenRange) ?u32 {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= context.tokens.len);

    if (context.front.language != .typescript) return null;

    var current = bounds.start;
    var advanced = false;

    for (0..cast_depth_max) |_| {
        const keyword_index = bounded_loops.significant_in_range(context, .{
            .end = bounds.end,
            .start = current,
        }) orelse break;

        const token = context.tokens[keyword_index];
        const is_as = token.kind == .identifier and std.mem.eql(u8, context.text(token), as_word);

        if (!is_as) {
            const is_satisfies = token.is_keyword(.other) and
                std.mem.eql(u8, context.text(token), satisfies_word);

            if (!is_satisfies) break;
        }

        const next = bounded_loops.significant_in_range(context, .{
            .end = bounds.end,
            .start = keyword_index + 1,
        }) orelse break;

        const asserts_const = is_as and
            context.tokens[next].is_keyword(.constant) and
            std.mem.eql(u8, context.text(context.tokens[next]), const_word);

        if (asserts_const) {
            current = next + 1;
            advanced = true;

            continue;
        }

        const type_view = context.view_at(.type, context.tokens[next].offset) orelse break;
        const parent = type_view.parent() orelse break;
        const parent_kind = parent.javascript.kind();

        if (parent_kind != .as_expression) {
            if (parent_kind != .satisfies_expression) break;
        }

        const after = context.lexer_index_from(type_view.span().end());
        if (after <= next) break;
        if (after > bounds.end) break;

        current = after;
        advanced = true;
    }

    return if (advanced) current else null;
}

pub fn advance_write_chain(
    context: *const Context,
    bounds: struct { cursor: u32, end: u32, root_start: u32 },
) ?u32 {
    assert(bounds.cursor <= bounds.end);
    assert(bounds.root_start <= bounds.cursor);

    if (!is_javascript(context)) return null;
    if (bounds.cursor >= bounds.end) return null;

    const token = context.tokens[bounds.cursor];
    if (is_non_null_bang(context, token)) return bounds.cursor + 1;

    if (cast_suffix_end(context, .{ .end = bounds.end, .start = bounds.cursor })) |after_cast| {
        return after_cast;
    }

    if (token.is_punctuation(.paren_close)) {
        const open = context.pairs.partner_of(bounds.cursor) orelse return null;
        if (open >= bounds.root_start) return null;

        const after = bounded_loops.significant_in_range(context, .{
            .end = bounds.end,
            .start = bounds.cursor + 1,
        }) orelse return null;

        const postfix = is_member_dot(context, context.tokens[after]) or
            is_non_null_bang(context, context.tokens[after]);

        if (postfix) {
            return bounds.cursor + 1;
        }
    }

    return null;
}

pub fn reported_path_range(context: *const Context, condition: TokenRange) ?TokenRange {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var cursor = condition.start;

    for (0..condition.end - condition.start) |_| {
        if (cursor >= condition.end) break;

        const rest: TokenRange = .{ .end = condition.end, .start = cursor };
        const token = context.tokens[cursor];

        if (type_assertion_operand(context, rest)) |operand| {
            cursor = operand;

            continue;
        }

        if (cast_suffix_end(context, rest)) |after_cast| {
            cursor = after_cast;

            continue;
        }

        if (token.is_punctuation(.paren_open)) {
            if (parenthesized_member_range(context, rest)) |found| return found;

            cursor += 1;

            continue;
        }

        if (!is_path_root(context, cursor)) {
            cursor += 1;

            continue;
        }

        if (cursor > condition.start) {
            if (is_member_dot(context, context.tokens[cursor - 1])) {
                cursor += 1;

                continue;
            }
        }

        var path: Path = .{ .count = 1, .segments = undefined };
        path.segments[0] = context.text(token);

        const member_end = extend_path_members(
            context,
            &path,
            .{ .end = condition.end, .start = cursor + 1 },
            false,
        );

        const after_call = member_end < condition.end and
            (context.tokens[member_end].is_punctuation(.paren_open) or
                opens_javascript_call(context, .{ .end = condition.end, .start = member_end }));

        if (!after_call) {
            return trim_trailing_non_null(context, .{ .end = member_end, .start = cursor });
        }

        cursor = member_end;
    }

    return null;
}

fn trim_trailing_non_null(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var end = range.end;

    for (0..range.end - range.start - 1) |_| {
        if (!is_non_null_bang(context, context.tokens[end - 1])) break;

        end -= 1;
    }

    assert(end > range.start);

    return .{ .end = end, .start = range.start };
}

fn parenthesized_member_range(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(context.tokens[range.start].is_punctuation(.paren_open));

    const base = read_parenthesized_base(context, range) orelse return null;
    var path = base.path;

    const member_end = extend_path_members(
        context,
        &path,
        .{ .end = range.end, .start = base.end },
        false,
    );

    if (member_end == base.end) return null;

    if (path.count == base.path.count) {
        const named = peel_typescript_expression(context, .{
            .end = member_end,
            .start = range.start,
        });

        return if (named.start < named.end) named else null;
    }

    const calls_member = member_end < range.end and
        (context.tokens[member_end].is_punctuation(.paren_open) or
            opens_javascript_call(context, .{ .end = range.end, .start = member_end }));

    if (calls_member) {
        return null;
    }

    return trim_trailing_non_null(context, .{ .end = member_end, .start = range.start });
}

pub fn holds_a_constructor_call(context: *const Context, condition: TokenRange) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    if (!is_javascript(context)) return false;

    for (condition.start..condition.end) |position| {
        const index: u32 = @intCast(position);
        const token = context.tokens[index];
        if (!token.is_keyword(.other)) continue;
        if (!std.mem.eql(u8, context.text(token), new_word)) continue;

        const next = bounded_loops.significant_in_range(context, .{
            .end = condition.end,
            .start = index + 1,
        }) orelse continue;

        if (context.tokens[next].is_punctuation(.dot)) continue;
        return true;
    }

    return false;
}

pub fn written_by_pattern_or_for(context: *const Context, target: Target) bool {
    assert(target.start >= target.range.start);
    assert(target.end <= target.range.end);

    if (!is_javascript(context)) return false;
    if (written_by_for_target(context, target)) return true;
    return written_by_object_pattern(context, target);
}

fn written_by_for_target(context: *const Context, target: Target) bool {
    assert(target.start < target.end);
    assert(target.end <= target.range.end);

    const view = enclosing_loop(context, context.tokens[target.start].offset) orelse return false;
    if (view.javascript.kind() != .for_in_statement) return false;

    const loop_index = context.lexer_index_at(view.span().offset) orelse return false;

    const open = for_header_open(context, .{
        .limit = target.range.end,
        .loop_index = loop_index,
    }) orelse return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (target.start <= open) return false;
    if (target.end > close) return false;

    const separator = find_for_in_of(context, .{
        .end = close,
        .start = open + 1,
    }) orelse return false;

    if (target.end > separator) return false;

    const first = bounded_loops.significant_in_range(context, .{
        .end = separator,
        .start = open + 1,
    }) orelse return false;

    if (declares_binding_keyword(context.tokens[first])) return false;

    const lhs = bounded_loops.trimmed_range(context, .{ .end = separator, .start = first });

    if (lhs.start == target.start) {
        if (lhs.end == target.end) return true;
    }

    return target_in_pattern(context, target, lhs);
}

fn for_header_open(context: *const Context, bounds: struct { limit: u32, loop_index: u32 }) ?u32 {
    assert(bounds.loop_index < context.tokens.len);
    assert(bounds.limit <= context.tokens.len);

    var cursor = control.significant_after(context, bounds.loop_index + 1) orelse return null;
    if (cursor >= bounds.limit) return null;

    const token = context.tokens[cursor];

    if (token.is_keyword(.other)) {
        if (std.mem.eql(u8, context.text(token), await_word)) {
            cursor = control.significant_after(context, cursor + 1) orelse return null;
            if (cursor >= bounds.limit) return null;
        }
    }

    if (!context.tokens[cursor].is_punctuation(.paren_open)) return null;
    return cursor;
}

fn find_for_in_of(context: *const Context, bounds: struct { end: u32, start: u32 }) ?u32 {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[bounds.start..bounds.end], bounds.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_keyword(.other)) continue;
        if (scan.word_in(&iteration_words, context.text(token))) return @intCast(offset);
    }

    return null;
}

fn written_by_object_pattern(context: *const Context, target: Target) bool {
    assert(target.start < target.end);
    assert(target.end <= target.range.end);

    if (!in_pattern_target_slot(context, target)) return false;

    const outer = outermost_pattern_group(context, target) orelse return false;
    if (!outer.saw_object) return false;

    const after = bounded_loops.significant_in_range(context, .{
        .end = target.range.end,
        .start = outer.close + 1,
    }) orelse return false;

    if (!context.tokens[after].is_punctuation(.assign)) return false;

    if (context.significant_before(outer.open)) |before| {
        if (declares_binding_keyword(context.tokens[before])) return false;
    }

    return !is_parameter_default(context, .{
        .assign = after,
        .open = outer.open,
        .range_end = target.range.end,
    });
}

fn outermost_pattern_group(context: *const Context, target: Target) ?PatternBounds {
    assert(target.start >= target.range.start);
    assert(target.end <= target.range.end);

    var cursor = target.start;
    var outer: ?PatternBounds = null;
    var saw_object = false;

    for (0..pattern_depth_max) |_| {
        const opener = enclosing_pattern_opener(context, .{
            .position = cursor,
            .range_start = target.range.start,
        }) orelse break;

        const close = matching_delimiter_end(context, .{
            .end = target.range.end,
            .open = opener,
        }) orelse return null;

        if (close < target.end) return null;

        if (context.tokens[opener].kind == .block_start) {
            saw_object = true;
        } else if (context.tokens[opener].is_punctuation(.bracket_open)) {
            if (is_subscript_bracket(context, opener)) return null;

            const annotated = close + 1 < target.range.end and
                context.tokens[close + 1].is_punctuation(.colon);

            if (annotated) {
                return null;
            }
        } else {
            return null;
        }

        outer = .{ .close = close, .open = opener, .saw_object = saw_object };
        cursor = opener;

        if (in_default_value_at(context, .{
            .position = opener,
            .range_start = target.range.start,
        })) return null;
    }

    return outer;
}

fn target_in_pattern(context: *const Context, target: Target, lhs: TokenRange) bool {
    assert(target.start >= lhs.start);
    assert(target.end <= lhs.end);

    if (!in_pattern_target_slot(context, target)) return false;

    const bounded: Target = .{ .end = target.end, .range = lhs, .start = target.start };
    const outer = outermost_pattern_group(context, bounded) orelse return false;

    return outer.open == lhs.start and outer.close + 1 == lhs.end;
}

fn in_pattern_target_slot(context: *const Context, target: Target) bool {
    assert(target.start < target.end);
    assert(target.end <= target.range.end);

    if (bounded_loops.significant_in_range(context, .{
        .end = target.range.end,
        .start = target.end,
    })) |after| {
        if (context.tokens[after].is_punctuation(.colon)) return false;
    }

    return !in_default_value_at(context, .{
        .position = target.start,
        .range_start = target.range.start,
    });
}

fn in_default_value_at(
    context: *const Context,
    bounds: struct { position: u32, range_start: u32 },
) bool {
    assert(bounds.range_start <= bounds.position);
    assert(bounds.position <= context.tokens.len);

    var depth: u32 = 0;

    for (0..bounds.position - bounds.range_start) |step| {
        const cursor = bounds.position - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            if (depth == 0) return false;

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return false;
        if (token.is_punctuation(.colon)) return false;
        if (token.is_punctuation(.assign)) return true;
    }

    return false;
}

fn enclosing_pattern_opener(
    context: *const Context,
    bounds: struct { position: u32, range_start: u32 },
) ?u32 {
    assert(bounds.range_start <= bounds.position);
    assert(bounds.position <= context.tokens.len);

    var depth: u32 = 0;

    for (0..bounds.position - bounds.range_start) |step| {
        const cursor = bounds.position - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            if (depth == 0) {
                if (token.is_punctuation(.paren_open)) return null;

                const opens_code = token.kind == .block_start and
                    context.view_at(.block, token.offset) != null;

                if (opens_code) return null;

                assert(cursor >= bounds.range_start);

                return cursor;
            }

            depth -= 1;
        }
    }

    return null;
}

fn matching_delimiter_end(context: *const Context, bounds: struct { end: u32, open: u32 }) ?u32 {
    assert(bounds.open < bounds.end);
    assert(bounds.end <= context.tokens.len);

    if (context.pairs.partner_of(bounds.open)) |closed| {
        if (closed > bounds.open) {
            if (closed < bounds.end) return closed;
        }
    }

    const token = context.tokens[bounds.open];
    if (token.kind != .block_start) return null;

    var depth: u32 = 1;

    for (context.tokens[bounds.open + 1 .. bounds.end], bounds.open + 1..) |held, index| {
        if (held.kind == .block_start) {
            depth += 1;

            continue;
        }

        if (held.kind == .block_end) {
            depth -= 1;

            if (depth == 0) return @intCast(index);
        }
    }

    return null;
}

fn declares_binding_keyword(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(token.offset <= std.math.maxInt(u32));

    return token.is_keyword(.constant) or
        token.is_keyword(.declare) or
        token.is_keyword(.mutable);
}

fn is_parameter_default(
    context: *const Context,
    bounds: struct { assign: u32, open: u32, range_end: u32 },
) bool {
    assert(bounds.open < bounds.assign);
    assert(bounds.assign < bounds.range_end);

    const before = context.significant_before(bounds.open) orelse return false;
    if (!context.tokens[before].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(before) orelse return false;
    if (close <= bounds.assign) return false;

    if (control.significant_after(context, close + 1)) |after| {
        const token = context.tokens[after];

        if (token.is_punctuation(.other)) {
            if (std.mem.eql(u8, context.text(token), arrow_mark)) return true;
        }

        if (token.kind == .block_start) return true;
    }

    const before_paren = context.significant_before(before) orelse return false;
    const previous = context.tokens[before_paren];
    return previous.is_keyword(.function) or previous.kind == .identifier;
}

fn is_subscript_bracket(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.bracket_open));

    const before = context.significant_before(open) orelse return false;
    const previous = context.tokens[before];

    if (previous.kind == .identifier) return true;
    if (previous.kind == .number) return true;
    if (previous.kind == .string) return true;
    if (previous.is_punctuation(.bracket_close)) return true;

    if (previous.is_punctuation(.paren_close)) {
        if (context.pairs.partner_of(before)) |open_paren| {
            if (context.significant_before(open_paren)) |header_kw| {
                const kw = context.tokens[header_kw];
                if (kw.is_keyword(.branch)) return false;
                if (kw.is_keyword(.loop)) return false;
            }
        }

        return true;
    }
    if (is_this(context, previous)) return true;
    if (is_optional_chain(context, previous)) return true;
    if (is_non_null_bang(context, previous)) return true;

    if (previous.is_keyword(.other)) {
        if (std.mem.eql(u8, context.text(previous), "super")) return true;
    }

    if (context.significant_before(before)) |dot| {
        if (is_member_dot(context, context.tokens[dot])) return true;
    }

    return false;
}

pub fn record_pattern_hazards(context: *const Context, site: AssignSite, state: *BodyState) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    if (!is_javascript(context)) return;

    const close = bounded_loops.significant_last_in(context, site.before()) orelse return;
    const close_token = context.tokens[close];
    const is_pattern_close = close_token.kind == .block_end or
        close_token.is_punctuation(.bracket_close);

    if (!is_pattern_close) return;

    const open = pattern_open_before(context, .{
        .close = close,
        .start = site.range.start,
    }) orelse return;

    if (context.tokens[open].is_punctuation(.bracket_open)) {
        if (is_subscript_bracket(context, open)) return;
    }

    if (context.significant_before(open)) |before| {
        if (declares_binding_keyword(context.tokens[before])) return;
    }

    if (is_parameter_default(context, .{
        .assign = site.cursor,
        .open = open,
        .range_end = site.range.end,
    })) return;

    const pattern: TokenRange = .{ .end = close + 1, .start = open };
    var cursor = open + 1;

    for (0..close - open) |_| {
        if (cursor >= close) break;

        if (!is_path_root(context, cursor)) {
            cursor += 1;

            continue;
        }

        if (cursor > open + 1) {
            if (is_member_dot(context, context.tokens[cursor - 1])) {
                cursor += 1;

                continue;
            }
        }

        const parsed = read_path_span(context, .{ .end = close, .start = cursor }) orelse {
            cursor += 1;

            continue;
        };

        const item: Target = .{ .end = parsed.end, .range = pattern, .start = cursor };

        if (target_in_pattern(context, item, pattern)) {
            if (!bounded_loops.is_loop_local(context, site.loop, &parsed.path)) {
                state.resets.add(&parsed.path);
                state.record_write(&parsed.path);
            }
        }

        cursor = parsed.end;
    }
}

fn pattern_open_before(context: *const Context, bounds: struct { close: u32, start: u32 }) ?u32 {
    assert(bounds.start <= bounds.close);
    assert(bounds.close < context.tokens.len);

    if (context.pairs.partner_of(bounds.close)) |open| {
        if (open >= bounds.start) {
            if (open < bounds.close) return open;
        }
    }

    if (context.tokens[bounds.close].kind != .block_end) return null;

    var depth: u32 = 1;

    for (0..bounds.close - bounds.start) |step| {
        const cursor = bounds.close - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.kind == .block_end) {
            depth += 1;

            continue;
        }

        if (token.kind == .block_start) {
            depth -= 1;

            if (depth == 0) {
                assert(cursor >= bounds.start);

                return cursor;
            }
        }
    }

    return null;
}

pub fn unreassigned_condition_name(context: *const Context, loop: Loop) ?[]const u8 {
    assert(loop.condition.start < loop.condition.end);
    assert(loop.body.end <= context.tokens.len);

    if (condition_has_written_path(context, loop)) return null;

    const range = reported_path_range(context, loop.condition) orelse return null;
    const span = stream.span_of_range(
        context.tokens,
        .{ .start = range.start, .until = range.end },
    );

    return context.span_text(span);
}

pub fn opens_javascript_call(context: *const Context, bounds: TokenRange) bool {
    assert(bounds.end <= context.tokens.len);
    assert(bounds.start <= context.tokens.len);

    if (!is_javascript(context)) return false;

    var position = bounded_loops.significant_in_range(context, .{
        .end = bounds.end,
        .start = bounds.start,
    }) orelse {
        return false;
    };

    const postfix = is_optional_chain(context, context.tokens[position]) or
        is_non_null_bang(context, context.tokens[position]);

    if (postfix) {
        position = bounded_loops.significant_in_range(context, .{
            .end = bounds.end,
            .start = position + 1,
        }) orelse return false;
    }

    if (type_arguments_end(
        context,
        .{ .end = bounds.end, .start = position },
        position,
    )) |after_types| {
        position = bounded_loops.significant_in_range(context, .{
            .end = bounds.end,
            .start = after_types,
        }) orelse return false;
    }

    return context.tokens[position].is_punctuation(.paren_open);
}

pub fn unary_step_at(
    context: *const Context,
    options: struct { cursor: u32, end: u32 },
) ?UnaryStep {
    assert(options.cursor < options.end);
    assert(options.end <= context.tokens.len);

    const has_step = switch (context.front.language) {
        .go, .javascript, .typescript => true,
        else => false,
    };

    if (!has_step) return null;

    const token = context.tokens[options.cursor];
    if (!token.is_punctuation(.other)) return null;

    const text = context.text(token);
    if (std.mem.eql(u8, text, step_operators[0])) {
        return .{ .end = options.cursor + 1, .rising = true };
    }

    if (std.mem.eql(u8, text, step_operators[1])) {
        return .{ .end = options.cursor + 1, .rising = false };
    }

    if (options.cursor + 1 >= options.end) return null;

    const next = context.tokens[options.cursor + 1];
    if (!next.is_punctuation(.other)) return null;
    if (token.end() != next.offset) return null;
    if (!std.mem.eql(u8, context.text(next), text)) return null;
    if (std.mem.eql(u8, text, plus_mark)) return .{ .end = options.cursor + 2, .rising = true };
    if (std.mem.eql(u8, text, minus_mark)) return .{ .end = options.cursor + 2, .rising = false };
    return null;
}

pub fn record_unary_step(
    context: *const Context,
    state: *BodyState,
    options: struct {
        cursor: u32,
        loop: Loop,
        range: TokenRange,
        step: UnaryStep,
        unconditional: bool,
    },
) void {
    assert(options.cursor >= options.range.start);
    assert(options.step.end <= options.range.end);

    const path = bounded_loops.read_path_before(context, .{
        .end = options.cursor,
        .start = options.range.start,
    }) orelse found: {
        const after = bounded_loops.significant_in_range(context, .{
            .end = options.range.end,
            .start = options.step.end,
        }) orelse return;

        if (path_wrapped_after(context, .{ .end = options.range.end, .start = after })) |wrapped| {
            break :found wrapped;
        }

        const parsed = bounded_loops.read_path_span(context, .{
            .end = options.range.end,
            .start = after,
        }) orelse return;

        break :found parsed.path;
    };

    if (bounded_loops.is_loop_local(context, options.loop, &path)) return;

    const step: Step = .{ .kind = .constant, .path = path, .rising = options.step.rising };

    if (options.unconditional) {
        state.steps.add(&step);
    } else {
        state.all_steps.add(&step);
        state.record_write(&path);
    }
}

pub fn stepped(context: *const Context, site: Site) bool {
    assert(site.offset >= site.range.start);
    assert(site.offset < context.tokens.len);

    if (site.offset < site.range.start + 1) return false;

    const operator = context.tokens[site.offset - 1];
    if (!operator.is_punctuation(.other)) return false;

    const text = context.text(operator);
    if (scan.word_in(&step_operators, text)) return true;
    if (site.offset < site.range.start + 2) return false;

    const doubled = context.tokens[site.offset - 2];
    if (!doubled.is_punctuation(.other)) return false;
    if (doubled.end() != operator.offset) return false;
    if (!scan.word_in(&step_words, text)) return false;
    return std.mem.eql(u8, context.text(doubled), text);
}

pub fn written_through_a_cast(context: *const Context, site: Site, end: u32) bool {
    assert(site.offset < end);
    assert(end <= context.tokens.len);

    if (!is_javascript(context)) return false;

    const first = context.tokens[site.offset];

    if (first.kind == .identifier) {
        if (bounded_loops.stored(context, site.offset)) return true;
    }

    const target_end = context.tokens[end - 1].end();
    var current = context.view_at(.name, first.offset) orelse return false;
    var is_cast = false;

    for (0..bounded_loops.group_depth_max) |_| {
        const parent = current.parent() orelse break;
        const span = parent.span();
        const is_member = span.offset == first.offset and span.end() <= target_end;

        if (!is_member) {
            if (!wraps_a_target(&.{ .operand = current, .parent = parent })) break;

            is_cast = true;
        }

        current = parent;
    }

    if (!is_cast) return false;

    const opened = context.lexer_index_from(current.span().offset);
    const closed = context.significant_from(current.span().end()) orelse return false;
    if (closed >= site.range.end) return false;
    if (opened < site.range.start) return false;
    if (bounded_loops.assigns_at(context, closed)) return true;
    if (steps_at(context, closed)) return true;
    return opened > site.range.start and steps_at(context, opened - 1);
}

pub fn path_wrapped_before(context: *const Context, range: TokenRange) ?Path {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (!is_javascript(context)) return null;

    const last = bounded_loops.significant_last_in(context, range) orelse return null;
    const close = context.tokens[last];
    if (!close.is_punctuation(.paren_close)) return null;

    const start = @max(range.start, last -| wrapped_scan_max);

    for (start..last) |index| {
        const site: TokenRange = .{ .end = range.end, .start = @intCast(index) };
        const wrapped = path_wrapped_at(context, site) orelse continue;
        if (wrapped.end == close.end()) return wrapped.path;
    }

    return null;
}

fn path_wrapped_after(context: *const Context, range: TokenRange) ?Path {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (!is_javascript(context)) return null;

    const open = context.tokens[range.start];
    if (!open.is_punctuation(.paren_open)) return null;

    const end = @min(range.end, range.start + wrapped_scan_max);

    for (range.start..end) |index| {
        const site: TokenRange = .{ .end = range.end, .start = @intCast(index) };
        const wrapped = path_wrapped_at(context, site) orelse continue;
        if (wrapped.offset == open.offset) return wrapped.path;
    }

    return null;
}

fn path_wrapped_at(
    context: *const Context,
    range: TokenRange,
) ?struct { end: u32, offset: u32, path: Path } {
    assert(range.start < range.end);
    assert(is_javascript(context));

    const first = context.tokens[range.start];
    const is_receiver = is_this(context, first);

    if (!is_receiver) {
        if (first.kind != .identifier) return null;
    }

    const parsed = bounded_loops.read_path_span(context, range) orelse return null;
    const target_end = context.tokens[parsed.end - 1].end();
    const operand = if (is_receiver) range.start + receiver_property_offset else range.start;
    if (operand >= parsed.end) return null;

    var current = context.view_at(.name, context.tokens[operand].offset) orelse return null;

    for (0..bounded_loops.group_depth_max) |_| {
        const parent = current.parent() orelse return null;
        const span = parent.span();
        const is_member = span.offset == first.offset and span.end() <= target_end;

        if (!is_member) {
            if (!wraps_a_target(&.{ .operand = current, .parent = parent })) {
                if (!writes_its_operand(&.{ .operand = current, .parent = parent })) return null;

                const held = current.span();
                return .{ .end = held.end(), .offset = held.offset, .path = parsed.path };
            }
        }

        current = parent;
    }

    return null;
}

fn writes_its_operand(options: *const struct { operand: View, parent: View }) bool {
    assert(options.parent == .javascript);
    assert(options.parent.index() < options.operand.index());

    return switch (options.parent.javascript.kind()) {
        .assignment_expression,
        .augmented_assignment_expression,
        => options.parent.span().offset == options.operand.span().offset,
        .update_expression => true,
        else => false,
    };
}

fn wraps_a_target(options: *const struct { operand: View, parent: View }) bool {
    assert(options.parent == .javascript);
    assert(options.parent.index() < options.operand.index());

    return switch (options.parent.javascript.kind()) {
        .as_expression, .satisfies_expression => blk: {
            const start = options.parent.span().offset;
            break :blk start == options.operand.span().offset;
        },
        .non_null_expression, .parenthesized_expression => true,
        .type_assertion => options.parent.span().end() == options.operand.span().end(),
        else => false,
    };
}

fn steps_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(is_javascript(context));

    const token = context.tokens[index];
    return token.is_punctuation(.other) and scan.word_in(&step_operators, context.text(token));
}

pub fn matches_unary_step_expression(
    context: *const Context,
    held: TokenRange,
    target: *const Path,
) bool {
    assert(held.start < held.end);
    assert(target.count > 0);

    if (unary_step_at(context, .{ .cursor = held.start, .end = held.end })) |step| {
        const inner = bounded_loops.unwrapped_parens(context, .{
            .end = held.end,
            .start = step.end,
        });

        if (inner.start >= inner.end) return false;

        const parsed = bounded_loops.read_path_span(context, inner) orelse return false;
        if (!parsed.path.equal(target)) return false;

        return bounded_loops.significant_in_range(context, .{
            .end = inner.end,
            .start = parsed.end,
        }) == null;
    }

    const parsed = bounded_loops.read_path_span(context, held) orelse return false;
    if (!parsed.path.equal(target)) return false;

    const next = bounded_loops.significant_in_range(context, .{
        .end = held.end,
        .start = parsed.end,
    }) orelse return false;

    const step = unary_step_at(context, .{ .cursor = next, .end = held.end }) orelse return false;

    return bounded_loops.significant_in_range(context, .{
        .end = held.end,
        .start = step.end,
    }) == null;
}

pub fn condition_has_written_path(context: *const Context, loop: Loop) bool {
    assert(loop.condition.start < loop.condition.end);
    assert(loop.body.end <= context.tokens.len);

    const condition = loop.condition;
    var cursor = condition.start;

    for (0..condition.end - condition.start) |_| {
        if (cursor >= condition.end) break;

        if (cast_suffix_end(context, .{ .end = condition.end, .start = cursor })) |after_cast| {
            cursor = after_cast;

            continue;
        }

        if (cursor > condition.start) {
            if (is_member_dot(context, context.tokens[cursor - 1])) {
                cursor += 1;

                continue;
            }
        }

        const parsed = read_path_span(context, .{ .end = condition.end, .start = cursor }) orelse {
            cursor += 1;

            continue;
        };

        if (bounded_loops.path_written_in_loop(context, loop, &parsed.path)) return true;

        cursor = @max(parsed.end, cursor + 1);
    }

    return false;
}

pub fn scan_condition_hazards(
    context: *const Context,
    range: TokenRange,
    loop: Loop,
    state: *BodyState,
) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (skip_callable_in_expression(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        if (unary_step_at(context, .{ .cursor = cursor, .end = range.end })) |step| {
            record_unary_step(context, state, .{
                .cursor = cursor,
                .loop = loop,
                .range = range,
                .step = step,
                .unconditional = false,
            });

            cursor = step.end;

            continue;
        }

        bounded_loops.record_assign_hazard(
            context,
            .{ .cursor = cursor, .loop = loop, .range = range },
            state,
        );

        cursor += 1;
    }
}

pub fn scan_branch_condition_steps(
    context: *const Context,
    cursor: u32,
    loop: Loop,
    state: *BodyState,
) void {
    assert(cursor < context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    if (!context.tokens[cursor].is_keyword(.branch)) return;
    if (bounded_loops.follows_an_else_keyword(context, cursor)) return;

    const condition = control.condition_of(context, cursor);
    if (condition.start >= condition.end) return;

    scan_expression_steps(context, condition, loop, state);
}

pub fn scan_expression_steps(
    context: *const Context,
    range: TokenRange,
    loop: Loop,
    state: *BodyState,
) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (skip_callable_in_expression(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        const token = context.tokens[cursor];
        if (stops_unconditional_expression(context, token)) break;

        if (unary_step_at(context, .{ .cursor = cursor, .end = range.end })) |step| {
            record_unary_step(context, state, .{
                .cursor = cursor,
                .loop = loop,
                .range = range,
                .step = step,
                .unconditional = true,
            });

            cursor = step.end;

            continue;
        }

        bounded_loops.record_assign_step(
            context,
            .{ .cursor = cursor, .loop = loop, .range = range },
            state,
        );

        cursor += 1;
    }
}

fn skip_callable_in_expression(
    context: *const Context,
    bounds: struct { cursor: u32, end: u32 },
) ?u32 {
    assert(bounds.cursor < bounds.end);
    assert(bounds.end <= context.tokens.len);

    const offset = context.tokens[bounds.cursor].offset;
    const view = context.view_at(.lambda, offset) orelse
        context.view_at(.function, offset) orelse return null;

    const after = context.lexer_index_from(view.span().end());
    if (after <= bounds.cursor) return null;
    return @min(after, bounds.end);
}

fn stops_unconditional_expression(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (token.is_keyword(.branch)) return true;
    if (token.is_punctuation(.ampersand_double)) return true;
    if (token.is_punctuation(.bar_double)) return true;
    if (!token.is_punctuation(.other)) return false;
    return scan.word_in(&short_circuit_marks, context.text(token));
}

pub fn clock_call(context: *const Context, options: ClockOptions) ?ClockSide {
    assert(is_javascript(context));
    assert(options.callee >= options.start);
    assert(options.close > options.open);

    if (bounded_loops.significant_in_range(context, .{
        .end = options.close,
        .start = options.open + 1,
    }) != null) {
        return null;
    }

    if (options.callee < options.start + 2) return null;
    if (!bounded_loops.dots_only(context, context.tokens[options.callee - 1])) return null;

    const parsed = read_path_span(context, .{
        .end = options.callee + 1,
        .start = options.start,
    }) orelse return null;

    if (parsed.end != options.callee + 1) return null;

    var base: usize = 0;

    if (parsed.path.count > 2) {
        if (scan.word_in(&global_prefixes, parsed.path.segments[0])) {
            base = 1;
        }
    }

    const parts = parsed.path.segments[base..parsed.path.count];

    if (parts.len == 2) {
        if (std.mem.eql(u8, parts[1], now_word)) {
            if (std.mem.eql(u8, parts[0], date_word)) return .{};
            if (std.mem.eql(u8, parts[0], performance_word)) return .{};
        }
    }

    const reads_the_clock = parts.len == 3 and
        std.mem.eql(u8, parts[0], process_word) and
        std.mem.eql(u8, parts[1], hrtime_word) and
        std.mem.eql(u8, parts[2], bigint_word);

    if (reads_the_clock) {
        return .{};
    }

    return null;
}

pub fn chained_branch_of(alternate: View) ?View {
    assert(alternate.index() < alternate.node_count());
    assert(alternate.node_count() > 0);

    if (alternate != .javascript) return null;
    if (alternate.javascript.kind() != .else_clause) return null;

    const child = alternate.child_first() orelse return null;
    if (child.category() == .branch) return child;
    return null;
}

pub fn unwrapped_else_block(alternate: View) ?View {
    assert(alternate.index() < alternate.node_count());
    assert(alternate.node_count() > 0);

    if (alternate != .javascript) return null;
    if (alternate.javascript.kind() != .else_clause) return null;
    return alternate.child_first() orelse alternate;
}

pub fn is_else_clause(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.node_count() > 0);

    return view == .javascript and view.javascript.kind() == .else_clause;
}

pub fn try_arms_at(context: *const Context, range: TokenRange, loop: Loop) ?ArmList {
    assert(is_javascript(context));
    assert(range.start < range.end);
    assert(loop.body.end <= context.tokens.len);

    const view = context.view_at(.@"try", context.tokens[range.start].offset) orelse return null;
    const after = @min(context.lexer_index_from(view.span().end()), range.end);
    if (after <= range.start) return null;

    var arms: ArmList = .{ .after = after };
    var children = view.children();
    var try_block: ?View = null;
    var catch_block: ?View = null;
    var finally_block: ?View = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.javascript.kind()) {
            .statement_block => if (try_block == null) {
                try_block = child;
            },
            .catch_clause => catch_block = child.child_first_of(.block) orelse return arms,
            .finally_clause => finally_block = child.child_first_of(.block) orelse return arms,
            else => {},
        }
    }

    const held_try = try_block orelse return arms;

    const finally_exits = if (finally_block) |block|
        bounded_loops.arm_exits_loop(context, block, loop)
    else
        false;

    if (finally_block) |block| {
        arms.tail = bounded_loops.view_inner_range(context, block, loop.body.end);
    }

    const try_arm: Arm = .{
        .exits = bounded_loops.arm_exits_loop(context, held_try, loop) or finally_exits,
        .range = bounded_loops.view_inner_range(context, held_try, loop.body.end),
    };

    if (!arms.add(try_arm)) return arms;

    if (catch_block) |block| {
        const catch_arm: Arm = .{
            .exits = bounded_loops.arm_exits_loop(context, block, loop) or finally_exits,
            .range = bounded_loops.view_inner_range(context, block, loop.body.end),
        };

        if (!arms.add(catch_arm)) return arms;
    }

    arms.exhaustive = true;

    return arms;
}

pub fn switch_arms_at(context: *const Context, range: TokenRange, loop: Loop) ?ArmList {
    assert(is_javascript(context));
    assert(range.start < range.end);
    assert(loop.body.end <= context.tokens.len);

    const view = context.view_at(.match, context.tokens[range.start].offset) orelse return null;
    const after = @min(context.lexer_index_from(view.span().end()), range.end);
    if (after <= range.start) return null;

    var arms: ArmList = .{ .after = after };
    const body = view.child_first_of(.block) orelse return arms;
    var clauses: [bounded_loops.arm_count_max]SwitchClauseInfo = undefined;
    var count: u32 = 0;
    var has_default = false;
    var children = body.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const kind = child.javascript.kind();

        if (kind != .switch_case) {
            if (kind != .switch_default) continue;
        }

        if (kind == .switch_default) has_default = true;
        if (count == bounded_loops.arm_count_max) return arms;

        clauses[count] = switch_clause_information(context, child, loop);
        count += 1;
    }

    if (!has_default) return arms;
    if (count == 0) return arms;

    for (0..count) |position| {
        const clause = clauses[position];
        const empty = clause.range.start >= clause.range.end;
        const falls_through = empty and !clause.terminates_switch and position + 1 < count;
        if (falls_through) continue;

        if (!clause.terminates_switch) {
            if (position + 1 < count) {
                const next = clauses[position + 1];

                if (!arms.add(.{
                    .exits = !clause.has_continue and next.exits_loop,
                    .extra = next.range,
                    .range = clause.range,
                })) return arms;

                continue;
            }
        }

        if (!arms.add(.{ .exits = clause.exits_loop, .range = clause.range })) return arms;
    }

    arms.exhaustive = arms.count > 0;

    return arms;
}

fn switch_clause_information(context: *const Context, clause: View, loop: Loop) SwitchClauseInfo {
    assert(clause == .javascript);
    assert(loop.body.end <= context.tokens.len);

    const kind = clause.javascript.kind();
    const start_index = context.lexer_index_from(clause.span().offset);
    const end_index = @min(context.lexer_index_from(clause.span().end()), loop.body.end);

    const body_start = switch_clause_body_start(context, .{
        .end = end_index,
        .start = start_index,
    });

    const body_range = if (body_start) |start|
        bounded_loops.trimmed_range(context, .{ .end = end_index, .start = start })
    else
        TokenRange{ .end = end_index, .start = end_index };

    const has_continue = body_range.start < body_range.end and
        bounded_loops.continue_first_in(context, loop, body_range) < body_range.end;

    const statement_last = switch_clause_last_statement(clause, kind);

    const token_last = if (statement_last) |statement|
        context.significant_from(statement.span().offset)
    else
        null;

    const bounded_by_exit = !has_continue and token_last != null;
    const exits_loop = if (bounded_by_exit) blk: {
        const index = token_last.?;
        if (index < loop.body.start) break :blk false;
        if (index >= loop.body.end) break :blk false;
        break :blk bounded_loops.exits_loop_at(context, index, loop);
    } else false;

    const terminates_switch = exits_loop or has_continue or
        (token_last != null and
            (context.tokens[token_last.?].is_keyword(.@"break") or
                context.tokens[token_last.?].is_keyword(.@"continue")));

    return .{
        .exits_loop = exits_loop,
        .has_continue = has_continue,
        .range = body_range,
        .terminates_switch = terminates_switch,
    };
}

fn switch_clause_body_start(context: *const Context, bounds: struct { end: u32, start: u32 }) ?u32 {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= context.tokens.len);

    var depth: u32 = 0;
    var ternary_depth: u32 = 0;

    for (context.tokens[bounds.start..bounds.end], bounds.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.is_punctuation(.other)) {
            if (std.mem.eql(u8, context.text(token), question_mark)) {
                ternary_depth += 1;

                continue;
            }
        }

        if (!token.is_punctuation(.colon)) continue;

        if (ternary_depth > 0) {
            ternary_depth -= 1;

            continue;
        }

        const after: u32 = @intCast(offset + 1);
        if (after >= bounds.end) return null;

        assert(after > bounds.start);

        return after;
    }

    return null;
}

fn switch_clause_last_statement(clause: View, kind: scylla.javascript.Kind) ?View {
    assert(clause == .javascript);
    assert(kind == .switch_case or kind == .switch_default);

    var children = clause.children();
    if (kind == .switch_case) _ = children.next() orelse return null;

    var last: ?View = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        last = child;
    }

    return last;
}

pub fn record_shrinking_container(
    context: *const Context,
    state: *BodyState,
    cursor: u32,
    range: TokenRange,
) void {
    assert(cursor >= range.start);
    assert(cursor < range.end);

    if (!is_javascript(context)) return;

    const method = container_method_at(context, cursor, range) orelse return;
    const is_shrink = scan.word_in(&shrinking_methods, method.name) or
        (std.mem.eql(u8, method.name, splice_word) and splice_is_pure_shrink(context, method.open));

    if (!is_shrink) return;

    if (bounded_loops.read_path_before(context, .{
        .end = method.dot,
        .start = range.start,
    })) |path| {
        state.shrinking_containers.add(&path);
    }
}

pub fn record_growing_container(
    context: *const Context,
    state: *BodyState,
    cursor: u32,
    range: TokenRange,
) void {
    assert(cursor >= range.start);
    assert(cursor < range.end);

    if (!is_javascript(context)) return;

    const method = container_method_at(context, cursor, range) orelse return;
    const is_grow = scan.word_in(&growing_methods, method.name) or
        (std.mem.eql(u8, method.name, splice_word) and
            argument_count(context, method.open) >= 3);

    if (!is_grow) return;

    if (bounded_loops.read_path_before(context, .{
        .end = method.dot,
        .start = range.start,
    })) |path| {
        state.growing_containers.add(&path);
    }
}

fn container_method_at(
    context: *const Context,
    cursor: u32,
    range: TokenRange,
) ?ContainerMethod {
    assert(cursor >= range.start);
    assert(cursor < range.end);

    if (cursor < range.start + 2) return null;
    if (cursor + 1 >= range.end) return null;
    if (context.tokens[cursor].kind != .identifier) return null;
    if (!context.tokens[cursor + 1].is_punctuation(.paren_open)) return null;
    if (!is_member_dot(context, context.tokens[cursor - 1])) return null;

    return .{
        .dot = cursor - 1,
        .name = context.text(context.tokens[cursor]),
        .open = cursor + 1,
    };
}

fn splice_is_pure_shrink(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const close = context.pairs.partner_of(open) orelse return false;
    if (close <= open + 1) return false;
    if (argument_count(context, open) != 2) return false;

    const comma = control.top_level_punctuation(
        context,
        .{ .end = close, .start = open + 1 },
        .comma,
    ) orelse return false;

    const delete_count_range = bounded_loops.unwrapped_parens(context, .{
        .end = close,
        .start = comma + 1,
    });

    if (delete_count_range.start >= delete_count_range.end) return false;

    if (delete_count_range.start + 1 == delete_count_range.end) {
        const first = context.tokens[delete_count_range.start];
        if (first.kind == .number) return number_is_nonzero(context.text(first));
    }

    return true;
}

fn argument_count(context: *const Context, open: u32) u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const close = context.pairs.partner_of(open) orelse return 0;
    if (close <= open + 1) return 0;
    if (bounded_loops.significant_in_range(context, .{
        .end = close,
        .start = open + 1,
    }) == null) {
        return 0;
    }

    var count: u32 = 1;
    var depth: u32 = 0;

    for (context.tokens[open + 1 .. close]) |token| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth == 0) {
            if (token.is_punctuation(.comma)) count += 1;
        }
    }

    assert(count < close - open + 1);

    return count;
}

pub fn containers_bound_sides(
    context: *const Context,
    options: ShrinkingBoundOptions,
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    if (options.state.containers.count > 0) {
        if (bounded_loops.container_bounds_sides(context, .{
            .containers = &options.state.containers,
            .kind = options.kind,
            .left = options.left,
            .relation = options.relation,
            .right = options.right,
        })) return true;
    }

    if (options.state.shrinking_containers.count == 0) return false;
    return shrinking_container_bounds_sides(context, options);
}

pub fn shrinking_container_bounds_sides(
    context: *const Context,
    options: ShrinkingBoundOptions,
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    var pure: PathList = .{};
    const shrinking = options.state.shrinking_containers;

    for (shrinking.items[0..shrinking.count]) |*path| {
        if (options.state.growing_containers.contains(path)) continue;
        if (options.state.resets.contains(path)) continue;

        pure.add(path);
    }

    if (pure.count == 0) return false;

    const is_less = options.relation == .less or options.relation == .less_equal;
    const is_greater = options.relation == .greater or options.relation == .greater_equal;

    const left_matches = switch (options.kind) {
        .assertion => is_greater,
        .guard => is_less or options.relation == .equal,
    };

    if (left_matches) {
        if (bounded_loops.expression_is_container_size(context, options.left, &pure)) return true;
    }

    const right_matches = switch (options.kind) {
        .assertion => is_less,
        .guard => is_greater or options.relation == .equal,
    };

    const right_is_size = right_matches and
        bounded_loops.expression_is_container_size(context, options.right, &pure);

    if (right_is_size) {
        return true;
    }

    return false;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(bounded_loops, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn expect_anchor(
    language: Language,
    options: *const struct { expected: []const u8, source: []const u8 },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.expected.len > 0);

    var findings = try testing.analyze(bounded_loops, language, options.source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    const at = findings.span(0);

    try std.testing.expectEqualStrings(options.expected, options.source[at.offset..at.end()]);
}

fn expect_naming(
    language: Language,
    options: *const struct { named: []const u8, source: []const u8 },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.named.len > 0);

    var findings = try testing.analyze(bounded_loops, language, options.source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), options.named) != null);
}

test "a javascript loop under case or after a brace label anchors correctly" {
    const case_member = "switch (x) {\n    case a.b:\n        while (it.next()) {}\n}\n";
    const case_const = "switch (x) {\n    case FOO:\n        while (it.next()) {}\n}\n";
    const do_try = "function f() {\n    do try { a(); break; } catch (e) { b(e); } while (1);\n}\n";
    const do_label = "function f() {\n    outer: do work(); while (1);\n}\n";
    const do_inline = "function f(a) {\n    if (a) { outer: do work(); while (1); }\n}\n";

    try expect_anchor(.javascript, &.{ .expected = "while", .source = case_member });
    try expect_anchor(.javascript, &.{ .expected = "while", .source = case_const });

    try expect_anchor(.javascript, &.{
        .expected = "outer",
        .source = "if (a) { outer: while (true) {} }\n",
    });

    try expect_anchor(.javascript, &.{
        .expected = "do",
        .source = "function f() {\n    do work(); while (1);\n}\n",
    });

    try expect_anchor(.javascript, &.{
        .expected = "do",
        .source = "function f() {\n    do; while (1);\n}\n",
    });

    try expect_anchor(.javascript, &.{ .expected = "do", .source = do_try });
    try expect_anchor(.javascript, &.{ .expected = "do", .source = do_label });
    try expect_anchor(.javascript, &.{ .expected = "outer", .source = do_inline });
}

test "a braceless javascript do-while reads its body for a bound" {
    const quiet = "function f(it) {\n    let count = 8;\n" ++
        "    do count -= 1; while (it.next());\n}\n";

    const bad = "function f(it) {\n    do work(); while (it.next());\n}\n";

    try testing.expect_quiet(bounded_loops, .javascript, quiet);
    try expect_naming(.javascript, &.{ .named = "until a call says stop", .source = bad });
}

test "a javascript call loop on this, super, literals, or optional chaining is reported" {
    const reported = [_][]const u8{
        "class C {\n    f() {\n        while (this.next()) {}\n    }\n}\n",
        "class C {\n    f() {\n        while (!this.eof()) {}\n    }\n}\n",
        "class C extends B {\n    f() {\n        while (super.moveNext()) {}\n    }\n}\n",
        "function f(frame) {\n    while (frame?.parentFrame()) {}\n}\n",
        "function f(frame) {\n    while (frame.parentFrame?.()) {}\n}\n",
        "function f(s) {\n    while (/\\s/.test(s)) {}\n}\n",
        "function f(s) {\n    while (\"abc\".includes(s)) {}\n}\n",
        "function f(a, b, t) {\n    while (![a, b].includes(t)) {}\n}\n",
    };

    for (reported) |source| {
        try expect_naming(.javascript, &.{ .named = "until a call says stop", .source = source });
    }
}

test "a three-clause javascript for header with keywords is not an iterating loop" {
    const reported = [_][]const u8{
        "class C {\n    f() {\n        for (; !this.eof();) {}\n    }\n}\n",
        "function f(x) {\n    for (; typeof x === \"undefined\";) {}\n}\n",
        "function f(flag) {\n    for (const start = now(); flag;) {}\n}\n",
        "function f(k, n, x) {\n    for (let j = 0; k < n && x instanceof Foo;) {}\n}\n",
        "function f(flag) {\n    for (let k = 0; flag; k += new Step().size) {}\n}\n",
        "function f(i, of) {\n    for (; i < of;) { work(); }\n}\n",
    };

    const quiet = [_][]const u8{
        "function f(items) {\n    for (const item of items) { work(item); }\n}\n",
        "function f(obj) {\n    for (const key in obj) { work(key); }\n}\n",
        "async function f(stream) {\n    for await (const chunk of stream) { work(chunk); }\n}\n",
    };

    for (reported) |source| try expect_count(.javascript, source, 1);
    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a javascript do-while condition judges its names" {
    const bad = [_][]const u8{
        "function f(a) {\n    do { work(); } while (a);\n}\n",
        "function f(a) {\n    do { work(); } while (a < 10);\n}\n",
    };

    const quiet = [_][]const u8{
        "function f(a) {\n    do { a = next(); } while (a);\n}\n",
        "function f(a) {\n    do { work(); } while (--a > 0);\n}\n",
    };

    for (bad) |source| {
        try expect_naming(.javascript, &.{ .named = "a is never reassigned", .source = source });
    }

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a javascript this path is judged and named in conditions" {
    const quiet = [_][]const u8{
        "class C {\n    f(limit) {\n" ++
            "        while (this.pos < limit) { this.pos += 1; }\n    }\n}\n",
        "class C {\n    f(max) {\n" ++
            "        while (this.items.length > max) { this.items.shift(); }\n    }\n}\n",
        "class C {\n    f(quote) {\n" ++
            "        while (this.peek != quote) { this.advance(); }\n    }\n}\n",
    };

    const bad = "class C {\n    f() {\n        while (this.pos < this.len) { work(); }\n    }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
    try expect_naming(.javascript, &.{ .named = "this.pos is never reassigned", .source = bad });
}

test "a typescript optional chain, non-null, cast, or grouped path stays intact" {
    const option = "function f(node: any) {\n    while (node?.parent) { node.seen = 1; }\n}\n";
    const bang = "function f(node: any) {\n    while (node!.parent) { node.seen = 1; }\n}\n";
    const paren = "function f(node: any) {\n    while ((node).parent) { node.seen = 1; }\n}\n";
    const cast_as = "function f(x: any) {\n    while ((x as Foo).done) { x.other = 1; }\n}\n";
    const cast_sat = "function f(x: any) {\n" ++
        "    while ((x satisfies Foo).done) { x.other = 1; }\n}\n";
    const angle = "function f(x: any) {\n    while (<Foo>x) { work(); }\n}\n";
    const angle_memory = "function f(x: any) {\n    while ((<Foo>x).done) { x.other = 1; }\n}\n";
    const quiet_as = "function f(x: any) {\n    while ((x as Foo).done) { x.done = false; }\n}\n";

    try expect_naming(.typescript, &.{
        .named = "node?.parent is never reassigned",
        .source = option,
    });

    try expect_naming(.typescript, &.{
        .named = "node!.parent is never reassigned",
        .source = bang,
    });

    try expect_naming(.typescript, &.{
        .named = "(node).parent is never reassigned",
        .source = paren,
    });

    try expect_naming(.typescript, &.{
        .named = "(x as Foo).done is never reassigned",
        .source = cast_as,
    });

    try expect_naming(.typescript, &.{
        .named = "(x satisfies Foo).done is never reassigned",
        .source = cast_sat,
    });

    try expect_naming(.typescript, &.{ .named = "x is never reassigned", .source = angle });

    try expect_naming(.typescript, &.{
        .named = "(<Foo>x).done is never reassigned",
        .source = angle_memory,
    });

    try testing.expect_quiet(bounded_loops, .typescript, quiet_as);
}

test "a javascript comma expression or call argument does not reset a loop counter" {
    const quiet = [_][]const u8{
        "function f(t) {\n    let pos = 0;\n    let x = 0;\n    let y = 0;\n" ++
            "    for (; ; pos += 1) {\n        if (pos > t) break;\n" ++
            "        x = pos, y = 0;\n    }\n}\n",
        "function f(t) {\n    let pos = 0;\n    let x = 0;\n    let y = 0;\n" ++
            "    for (; ; pos += 1) {\n        if (pos > t) break;\n" ++
            "        x = work(pos, y = 1);\n    }\n}\n",
    };

    const bad = "function f(t) {\n    let pos = 0;\n    let y = 0;\n" ++
        "    for (; ; pos += 1) {\n        if (pos > t) break;\n" ++
        "        [pos, y] = next();\n    }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
    try expect_count(.javascript, bad, 1);
}

test "a javascript constructor without parentheses counts as a call in a condition" {
    const quiet = "function f(limit) {\n    while (new Date - limit < 0) { work(); }\n}\n";

    try testing.expect_quiet(bounded_loops, .javascript, quiet);
}

test "a javascript object pattern assignment or bare for-of target writes the condition name" {
    const quiet = [_][]const u8{
        "function f(n) {\n    while (n) { ({ n } = next()); }\n}\n",
        "function f(n) {\n    while (n) { ({ a: n } = next()); }\n}\n",
        "function f(n, items) {\n    while (n) { for (n of items) { work(n); } }\n}\n",
        "function f(n, obj) {\n    while (n) { for (n in obj) { work(n); } }\n}\n",
    };

    const bad = [_][]const u8{
        "function f(n) {\n    while (n) { const { n: local } = next(); }\n}\n",
        "function f(n) {\n    while (n) { ({ n: x } = next()); }\n}\n",
        "function f(n, items) {\n    while (n) { for (const n of items) { work(n); } }\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);

    for (bad) |source| {
        try expect_naming(.javascript, &.{ .named = "n is never reassigned", .source = source });
    }
}

test "a comment in a loop header or empty/true condition does not hide an unbounded loop" {
    const reported = [_][]const u8{
        "function f() {\n    for (; /* c */ ;) {}\n}\n",
        "function f() {\n    while (true /* forever */) {}\n}\n",
        "function f() {\n    while (/* c */ true) {}\n}\n",
        "function f() {\n    while (\n        true // 1\n    ) {}\n}\n",
        "function f() {\n    while /* comment */ (true) {}\n}\n",
    };

    for (reported) |source| try expect_count(.javascript, source, 1);
}

test "an assertion before a labeled javascript loop exempts it" {
    const quiet = [_][]const u8{
        "function f() {\n    assert(true);\n    outer: while (true) {}\n}\n",
        "function f() {\n    assert(true);\n    outer: for (;;) {}\n}\n",
        "function f() {\n    assert(true);\n    outer: do {} while (true);\n}\n",
        "function f(running) {\n    assert(running);\n    outer: while (running) {}\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a javascript step inside a guard, assertion, or call condition bounds the loop" {
    const quiet = [_][]const u8{
        "function f(max) {\n    let i = 0;\n    while (true) {\n" ++
            "        if (++i > max) break;\n        work();\n    }\n}\n",
        "function f(max) {\n    let i = 0;\n    while (true) {\n" ++
            "        if (i++ >= max) throw new Error();\n        work();\n    }\n}\n",
        "function f(it, max) {\n    let i = 0;\n    while (it.next()) {\n" ++
            "        if (++i > max) break;\n    }\n}\n",
        "function f(it, n) {\n    while (it.next(--n)) {}\n}\n",
        "function f() {\n    let guard = 0;\n    while (true) {\n" ++
            "        assert(++guard <= 10);\n        work();\n    }\n}\n",
    };

    const bad = [_][]const u8{
        "function f(cond, max) {\n    let i = 0;\n    while (true) {\n" ++
            "        if (cond && ++i > max) break;\n        work();\n    }\n}\n",
        "function f(it, n) {\n    while (it.next(() => --n)) {}\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
    for (bad) |source| try expect_count(.javascript, source, 1);
}

test "a javascript always-true literal condition is reported as unbounded" {
    const reported = [_][]const u8{
        "function f() {\n    while (!0) {}\n}\n",
        "function f() {\n    do {} while (!0);\n}\n",
        "function f() {\n    while (!false) {}\n}\n",
        "function f() {\n    while (2) {}\n}\n",
        "function f() {\n    while (\"x\") {}\n}\n",
    };

    const quiet = [_][]const u8{
        "function f() {\n    do { work(); } while (false);\n}\n",
        "function f() {\n    do { work(); } while (0);\n}\n",
        "function f() {\n    do { work(); } while (!1);\n}\n",
    };

    for (reported) |source| {
        try expect_naming(.javascript, &.{ .named = "no upper bound", .source = source });
    }

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a javascript deadline clock guard bounds a polling loop" {
    const quiet = [_][]const u8{
        "async function f(predicate, deadline) {\n    while (!predicate()) {\n" ++
            "        if (Date.now() > deadline) return false;\n        await sleep(5);\n    }\n}\n",
        "function f(t1, config) {\n    for (let i = 1; ; i++) {\n" ++
            "        if (Date.now() - t1 >= config.timeBudget) break;\n    }\n}\n",
        "function f(start, timeout) {\n    while (true) {\n" ++
            "        if (performance.now() - start > timeout) break;\n    }\n}\n",
        "function f(end) {\n    while (true) {\n" ++
            "        if (process.hrtime.bigint() >= end) break;\n    }\n}\n",
    };

    const bad = "function f(deadline) {\n    while (true) {\n" ++
        "        if (Date.now() < deadline) break;\n    }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
    try expect_count(.javascript, bad, 1);
}

test "a javascript assignment of a call condition reports as a call loop unless bounded" {
    const reported = [_][]const u8{
        "function f(re, s) {\n    let m;\n    while (m = re.exec(s)) { work(m); }\n}\n",
        "function f(tokensRE, str) {\n    let match;\n" ++
            "    while ((match = tokensRE.exec(str))) { work(match); }\n}\n",
        "function f(re, s) {\n    let m;\n    while ((m = re.exec(s)) !== null) { work(m); }\n}\n",
    };

    const quiet = [_][]const u8{
        "function f(re, s, max) {\n    let m;\n    let i = 0;\n    while (m = re.exec(s)) {\n" ++
            "        if (++i > max) break;\n        work(m);\n    }\n}\n",
        "function f(re, s, max) {\n    let m;\n    let i = 0;\n" ++
            "    while ((m = re.exec(s)) !== null) {\n        if (++i > max) break;\n" ++
            "        work(m);\n    }\n}\n",
    };

    for (reported) |source| {
        try expect_naming(.javascript, &.{ .named = "until a call says stop", .source = source });
    }

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "javascript arms, else guards, and shrinking containers bound loops" {
    const quiet = [_][]const u8{
        "function f(a, max) {\n    let i = 0;\n    while (true) {\n" ++
            "        if (a) { i++; } else { i++; }\n        if (i > max) break;\n    }\n}\n",
        "function f(a, max) {\n    let i = 0;\n    while (true) {\n" ++
            "        if (a) i++; else i++;\n        if (i > max) break;\n    }\n}\n",
        "function f(a, b, max) {\n    let i = 0;\n    while (true) {\n" ++
            "        if (a) { i++; } else if (b) { i++; } else { return; }\n" ++
            "        if (i > max) break;\n    }\n}\n",
        "function f(max) {\n    let i = 0;\n    while (true) {\n" ++
            "        try { work(); } finally { i++; }\n        if (i > max) break;\n    }\n}\n",
        "function f(x, max) {\n    let i = 0;\n    while (true) {\n" ++
            "        switch (x) {\n            case 1:\n            case 2:\n" ++
            "                i++;\n                break;\n" ++
            "            default:\n                i++;\n                break;\n        }\n" ++
            "        if (i > max) break;\n    }\n}\n",
        "function f(max) {\n    let i = 0;\n    while (true) {\n" ++
            "        i++;\n        if (i > max) break; else work();\n    }\n}\n",
        "function f(list, max) {\n    while (true) {\n" ++
            "        list.splice(0, 1);\n        if (list.length < max) break;\n    }\n}\n",
    };

    const bad = [_][]const u8{
        "function f(x, max) {\n    let i = 0;\n    while (true) {\n" ++
            "        switch (x) {\n            case 1:\n                i++;\n" ++
            "                break;\n            case 2:\n                i++;\n" ++
            "                break;\n        }\n        if (i > max) break;\n    }\n}\n",
        "function f(list, max) {\n    while (true) {\n" ++
            "        list.splice(0, 1, 99);\n        if (list.length < max) break;\n    }\n}\n",
        "function f(list, max) {\n    while (true) {\n" ++
            "        list.push(1);\n        if (list.length < max) break;\n    }\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
    for (bad) |source| try expect_count(.javascript, source, 1);
}

test "a javascript clause loop without a condition is reported" {
    const source = "function f() {\n    for (;;) {\n        work();\n    }\n}\n";

    try expect_count(.javascript, source, 1);
}

test "a javascript while one is reported" {
    const source = "function f() {\n    while (1) {\n        work();\n    }\n}\n";

    try expect_count(.javascript, source, 1);
}

test "a do while true anchors at the do" {
    const source = "function f() {\n    do {\n        work();\n    } while (true);\n}\n";

    try testing.expect_anchors(bounded_loops, .javascript, source, &.{.{ 2, 5 }});
}

test "a prefix step in the clause bounds the loop" {
    const source = "function f(n: number) {\n    for (let i = 0; i < n; ++i) {\n" ++
        "        work(i);\n    }\n    for (; n >= 0; --n) {\n        work(n);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .typescript, source);
}

test "a strict comparison is judged like any comparison" {
    const strict = "function f(t: T) {\n    while (t.count === 0) {\n        work();\n    }\n}\n";
    const negated = "function f(t: T) {\n    while (t.state !== 1) {\n        work();\n    }\n}\n";

    const assigned = "function f(t: T) {\n    while (t.count === 0) {\n" ++
        "        t.count = next();\n    }\n}\n";

    try expect_naming(.typescript, &.{ .named = "t.count is never", .source = strict });
    try expect_naming(.typescript, &.{ .named = "t.state is never", .source = negated });
    try testing.expect_quiet(bounded_loops, .typescript, assigned);
}

test "a javascript decrement bounds a loop a call ends" {
    const source = "function f(it) {\n    while (it.hasNext()) {\n        count--;\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a step in the condition writes its name" {
    const source = "function f(i) {\n    while (i--) {\n        work();\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a javascript index target does not count its subscript as a pattern reset or write" {
    const quiet = [_][]const u8{
        "function f(s, stop, out) {\n" ++
            "    while (true) { if (s > stop) break; out[s] = 1; s++; }\n}\n",
        "function f(it, result, counter, max) {\n" ++
            "    while (it.next()) { result[counter++] = 1; if (counter >= max) return; }\n}\n",
        "function f(s, stop, out) {\n" ++
            "    while (true) { s += 1; out[s + 1] = 1; if (s > stop) break; }\n}\n",
    };

    const unreassigned = "function f(i, n, out) {\n" ++
        "    while (i < n) { ({ x: out[i] } = next()); }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);

    try expect_naming(.javascript, &.{ .named = "i is never reassigned", .source = unreassigned });
}

test "a braceless javascript for await loop followed by another statement stays quiet" {
    const quiet = [_][]const u8{
        "async function f(a) {\n    for await (const k of a) c();\n    t();\n}\n",
        "g(async () => {\n    if (x) {\n        for await (const k of a) c();\n" ++
            "        t();\n    }\n});\n",
        "([])('',async()=>{if(''){for await(k of a)c();t();}})\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .javascript, source);
}

test "a typescript trailing non-null assertion is stripped from the reported binding name" {
    const bare = "export function d(flag: boolean | null): void {\n    while (flag!) {}\n}\n";
    const field = "export function d(obj: { flag: boolean | null }): void {\n" ++
        "    while (obj.flag!) {}\n}\n";
    const inner = "export function d(node: any): void {\n    while (node!.parent!) {}\n}\n";

    try expect_naming(.typescript, &.{ .named = "; flag is never reassigned", .source = bare });

    try expect_naming(.typescript, &.{
        .named = "; obj.flag is never reassigned",
        .source = field,
    });

    try expect_naming(.typescript, &.{
        .named = "; node!.parent is never reassigned",
        .source = inner,
    });
}

test "a typescript constant behind a cast, satisfies, or non-null assertion folds" {
    const unbounded = [_][]const u8{
        "export function f(): void {\n    while (<boolean>true) {}\n}\n",
        "export function f(): void {\n    while (true!) {}\n}\n",
        "export function f(): void {\n    while (true as boolean) {}\n}\n",
        "export function f(): void {\n    while (true satisfies boolean) {}\n}\n",
        "export function f(): void {\n    while ((true as boolean)) {}\n}\n",
        "export function f(): void {\n    while (1 as number) {}\n}\n",
        "export function f(): void {\n    while (1 as const) {}\n}\n",
        "export function f(): void {\n    while (!(false as boolean)) {}\n}\n",
    };

    const quiet = [_][]const u8{
        "export function f(): void {\n    while (false as boolean) {}\n}\n",
        "export function f(): void {\n    while (0 as number) {}\n}\n",
        "export function f(): void {\n    while (<boolean>false) {}\n}\n",
    };

    for (unbounded) |source| {
        try expect_naming(.typescript, &.{ .named = "give it a fixed maximum", .source = source });
    }

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .typescript, source);
}

test "javascript template, new receiver, generic method, nested pattern, and raised bound" {
    const call_loops = [_][]const u8{
        "function f(s) {\n    while (`abc`.includes(s)) { work(); }\n}\n",
        "function f(s, t) {\n    while (`a${t}c`.includes(s)) { work(); }\n}\n",
        "function f(s) {\n    while (!`abc`.includes(s)) { work(); }\n}\n",
        "function f(s) {\n    do { work(); } while (`abc`.includes(s));\n}\n",
        "function f(s) {\n    for (; `abc`.includes(s);) { work(); }\n}\n",
        "function f() {\n    while (new Reader().next()) { work(); }\n}\n",
        "function f() {\n    while (!new Reader().next()) { work(); }\n}\n",
    };

    for (call_loops) |source| {
        try expect_naming(.javascript, &.{ .named = "until a call says stop", .source = source });
    }

    const plain_templates = [_][]const u8{
        "function f() {\n    while (`x`) { work(); }\n}\n",
        "function f() {\n    while (!``) { work(); }\n}\n",
        "function f() {\n    do { work(); } while (`x`);\n}\n",
        "function f() {\n    for (; `x`;) { work(); }\n}\n",
    };

    for (plain_templates) |source| {
        try expect_naming(.javascript, &.{ .named = "give it a fixed maximum", .source = source });
    }

    try testing.expect_quiet(bounded_loops, .javascript, "function f() {\n    while (``) {}\n}\n");

    const generic_writes = "class P {\n    m(out: Tok[]): void {\n" ++
        "        while (this._peek.type === Kind.A) { out.push(this._advance<Tok>()); }\n" ++
        "        while (this.pos < 10) { this.step<number>(1); }\n" ++
        "        while (this.items.length > 0) { this.items.shift<Tok>(); }\n" ++
        "    }\n}\n" ++
        "function g(it: Reader): void {\n    while (it.pos < 10) { it.step<number>(1); }\n}\n";

    try testing.expect_quiet(bounded_loops, .typescript, generic_writes);

    const nested_patterns = "function f(n, x) {\n" ++
        "    while (n) { [{ n }] = next(); }\n" ++
        "    while (n) { [{ a: n }] = next(); }\n" ++
        "    while (n) { [x, { n }] = next(); }\n" ++
        "    while (n) { [...{ n }] = next(); }\n" ++
        "    while (n) { work(); [{ n }] = next(); }\n" ++
        "    while (n) [{ n }] = next();\n}\n";

    try testing.expect_quiet(bounded_loops, .javascript, nested_patterns);

    const inline_steps = [_][]const u8{
        "export function f(max, work) {\n    let i = 0;\n" ++
            "    while (true) { if ((i += 1) > max) break; work(); }\n}\n",
        "export function f(max, work) {\n    let i = 0;\n" ++
            "    while (true) { if ((i = i + 1) > max) break; work(); }\n}\n",
        "import assert from \"node:assert\";\nexport function f(it, max) {\n    let i = 0;\n" ++
            "    while (it.next()) { assert((i += 1) <= max); }\n}\n",
        "export function f(it, n) {\n    while (it.next((n -= 1))) {}\n}\n",
    };

    for (inline_steps) |source| try testing.expect_quiet(bounded_loops, .javascript, source);

    const raised_bounds = [_][]const u8{
        "export function f(max, work) {\n    let i = 0;\n" ++
            "    while (true) { if (++i > max) break; max++; work(); }\n}\n",
        "export function f(max, work) {\n    let i = 0;\n" ++
            "    while (true) { i++; if (i > max) break; max++; work(); }\n}\n",
        "import assert from \"node:assert\";\nexport function f(it, count_max) {\n" ++
            "    let count = 0;\n" ++
            "    while (it.next()) {\n        assert(count < count_max);\n" ++
            "        count += 1;\n        count_max += 1;\n    }\n}\n",
    };

    for (raised_bounds) |source| try expect_count(.javascript, source, 1);
}
