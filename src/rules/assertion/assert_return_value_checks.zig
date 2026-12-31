const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value_groups = @import("assert_return_value_groups.zig");
const assert_return_value_languages = @import("assert_return_value_languages.zig");
const number_types = @import("number_types.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const Context = @import("../context.zig");
const Category = scylla.View.Category;
const Token = scylla.Token;
const View = scylla.View;

const Extent = struct {
    context: *const Context,
    end: u32,

    fn starts_inside(extent: Extent, position: u32) bool {
        assert(position < extent.context.front.node_count());

        return extent.context.view(position).span().offset < extent.end;
    }
};

const group_depth_max: u32 = 8;

const literals = [_][]const u8{
    "False",
    "None",
    "True",
    "false",
    "nil",
    "null",
    "true",
    "undefined",
    "unreachable",
};

const path_segment_max: u32 = 8;
const pointer_caret = "^";
const postfix_count_max: u32 = 4;
const postfix_operators = [_][]const u8{ "!", ".*", "?" };
const prefix_count_max: u32 = 4;
const rust_cast_type_tokens = [_][]const u8{ "&", "*", "::", "const", "dyn", "mut" };
const zig_leading_type_calls = [_][]const u8{ "@as", "@mulAdd", "lossyCast" };

pub fn ends_an_operand(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (value[index].ends_a_value()) return true;

    return closes_a_postfix(context, value, index);
}

fn closes_a_postfix(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    const text = context.text(value[index]);
    const previous = significant_previous(value, index) orelse return false;
    const unwraps = std.mem.eql(u8, text, "?");

    return switch (context.front.language) {
        .css, .go, .javascript, .markup, .python, .typescript => false,
        .odin => if (unwraps)
            value[previous].is_punctuation(.dot)
        else
            std.mem.eql(u8, text, pointer_caret) and value[previous].ends_a_value(),
        .rust => unwraps and value[previous].ends_a_value(),
        .zig => if (unwraps)
            value[previous].is_punctuation(.dot)
        else
            std.mem.eql(u8, text, ".*"),
    };
}

pub fn in_receiver_or_callee(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (call_is_member_or_callee(context, value, index)) return true;

    var cursor = index;

    for (0..group_depth_max) |_| {
        const open = enclosing_paren_open(value, cursor) orelse return false;

        if (matching_paren_close(value, open)) |close| {
            if (after_close_is_member_or_call(context, value, close)) return true;
        }

        cursor = open;
    }

    return false;
}

fn call_is_member_or_callee(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (value[index].kind != .identifier) return false;

    const open = next_significant(value, index + 1) orelse return false;
    if (!value[open].is_punctuation(.paren_open)) return false;

    const close = matching_paren_close(value, open) orelse return false;

    return after_close_is_member_or_call(context, value, close);
}

pub fn after_close_is_member_or_call(
    context: *const Context,
    value: []const Token,
    close: usize,
) bool {
    assert(close < value.len);
    assert(value.len <= context.tokens.len);

    const after = next_significant(value, close + 1) orelse return false;
    const token = value[after];

    if (token.is_punctuation(.paren_open)) return true;
    if (token.is_punctuation(.bracket_open)) return true;
    if (!token.is_punctuation(.dot)) return false;

    const member = next_significant(value, after + 1) orelse return false;

    return value[member].kind == .identifier or value[member].kind == .number;
}

pub fn nodes_inside(context: *const Context, category: Category, outer: View) []const u32 {
    assert(outer.index() < context.front.node_count());

    const positions = context.front.nodes_of(category);
    const first = std.sort.partitionPoint(u32, positions, outer.index(), is_at_or_before);
    const after = positions[first..];
    const extent: Extent = .{ .context = context, .end = outer.span().end() };
    const count = std.sort.partitionPoint(u32, after, extent, Extent.starts_inside);

    assert(count <= after.len);

    return after[0..count];
}

pub fn left_operand_slice(
    context: *const Context,
    value: []const Token,
    last: usize,
) []const Token {
    assert(last < value.len);
    assert(value.len <= context.tokens.len);

    var cursor = last;
    var start = last;

    for (0..group_depth_max * 2) |_| {
        cursor = peel_postfix_before(context, value, cursor);
        start = cursor;

        if (value[cursor].closes_a_group()) {
            const open = group_opener(value, cursor) orelse break;

            start = open;

            const before = significant_previous(value, open) orelse break;
            if (!continues_left_chain(context, value, before)) break;

            cursor = before;

            continue;
        }

        if (assert_return_value_groups.rust_literal_start(context, value, cursor)) |literal| {
            start = literal;

            break;
        }

        const before = significant_previous(value, cursor) orelse break;

        const is_separator = value[before].is_punctuation(.dot) or
            std.mem.eql(u8, context.text(value[before]), "::");

        if (is_separator) {
            const previous = significant_previous(value, before) orelse break;

            cursor = previous;

            continue;
        }

        if (std.mem.eql(u8, context.text(value[before]), "!")) {
            const before_bang = significant_previous(value, before);
            const unary = if (before_bang) |at| !value[at].ends_a_value() else true;

            if (unary) start = before;
        }

        break;
    }

    assert(start <= last);

    return value[start .. last + 1];
}

fn continues_left_chain(context: *const Context, value: []const Token, before: usize) bool {
    assert(before < value.len);
    assert(value.len <= context.tokens.len);

    const token = value[before];

    if (token.kind == .identifier) return true;
    if (closes_a_postfix(context, value, before)) return true;

    if (token.closes_a_group()) {
        const open = group_opener(value, before) orelse return false;

        if (significant_previous(value, open)) |keyword| {
            if (value[keyword].is_keyword(.branch)) return false;
            if (value[keyword].is_keyword(.match)) return false;
            if (value[keyword].is_keyword(.loop)) return false;
        }

        return true;
    }

    if (token.kind == .keyword) {
        return !token.is_keyword(.branch) and !token.is_keyword(.match) and
            !token.is_keyword(.@"return");
    }

    return std.mem.eql(u8, context.text(token), "!");
}

pub fn right_operand_slice(
    context: *const Context,
    value: []const Token,
    first: usize,
) []const Token {
    assert(first <= value.len);
    assert(value.len <= context.tokens.len);

    const start = next_significant(value, first) orelse return value[0..0];
    const cursor = skip_right_prefixes(context, value, start) orelse return value[start..];
    var end = advance_primary_end(value, cursor);

    for (0..group_depth_max * 2) |_| {
        const next = next_significant(value, end) orelse break;
        const token = value[next];

        if (token.opens_a_group()) {
            const close = matching_group_close(value, next) orelse break;

            end = close + 1;

            continue;
        }

        if (is_member_separator(context, token)) {
            const member = next_significant(value, next + 1) orelse break;

            end = member + 1;

            continue;
        }

        if (scan.word_in(&postfix_operators, context.text(token))) {
            end = next + 1;

            continue;
        }

        break;
    }

    assert(end >= start);
    assert(end <= value.len);

    return value[start..end];
}

fn is_at_or_before(node: u32, position: u32) bool {
    return position <= node;
}

fn is_member_separator(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (token.is_punctuation(.dot)) return true;
    return std.mem.eql(u8, context.text(token), "::");
}

fn skip_right_prefixes(context: *const Context, value: []const Token, start: usize) ?usize {
    assert(start < value.len);
    assert(value.len <= context.tokens.len);

    var cursor = start;

    for (0..prefix_count_max) |_| {
        if (context.front.language == .odin) {
            const text = context.text(value[cursor]);

            if (odin_cast_word(text)) {
                const open = next_significant(value, cursor + 1) orelse break;
                if (!value[open].is_punctuation(.paren_open)) break;

                const close = matching_paren_close(value, open) orelse break;

                cursor = next_significant(value, close + 1) orelse return null;

                continue;
            }

            if (std.mem.eql(u8, text, "auto_cast")) {
                cursor = next_significant(value, cursor + 1) orelse return null;

                continue;
            }
        }

        if (value[cursor].kind != .punctuation) break;
        if (value[cursor].opens_a_group()) break;

        cursor = next_significant(value, cursor + 1) orelse return null;
    }

    return cursor;
}

fn odin_cast_word(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "cast")) return true;
    return std.mem.eql(u8, text, "transmute");
}

fn advance_primary_end(value: []const Token, cursor: usize) usize {
    assert(cursor < value.len);
    assert(value.len <= std.math.maxInt(u32));

    if (value[cursor].opens_a_group()) {
        if (matching_group_close(value, cursor)) |close| {
            const after = close + 1;

            assert(after <= value.len);

            return after;
        }
    }

    const next = cursor + 1;

    assert(next <= value.len);

    return next;
}

pub fn slice_names_a_runtime_value(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var cursor: usize = 0;

    for (0..tokens.len) |_| {
        if (cursor >= tokens.len) break;

        const token = tokens[cursor];

        if (is_non_value_token(token)) {
            cursor += 1;

            continue;
        }

        const text = context.text(token);

        if (!is_dotted_identifier(tokens, cursor)) {
            if (names_a_shadowed_type(context, token, text)) return true;
        }

        if (skip_cast_or_type_tokens(context, tokens, cursor, text)) |after| {
            assert(after > cursor);

            cursor = after;

            continue;
        }

        if (is_dotted_identifier(tokens, cursor)) {
            cursor += 1;

            continue;
        }

        if (is_runtime_value_token(context, token, text)) return true;

        cursor += 1;
    }

    return false;
}

fn names_a_shadowed_type(context: *const Context, token: Token, text: []const u8) bool {
    assert(token.end() <= context.source.len);
    assert(text.len > 0);

    if (!word_is_cast(context, text)) {
        if (!support.is_primitive_type(context, text)) return false;
    }

    return assert_return_value_languages.binds_a_value(context, token);
}

fn is_non_value_token(token: Token) bool {
    if (!Token.is_significant(token.kind)) return true;
    if (token.kind == .string) return true;
    return token.kind == .number;
}

fn is_dotted_identifier(tokens: []const Token, cursor: usize) bool {
    assert(cursor < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (tokens[cursor].kind != .identifier) return false;
    if (cursor == 0) return false;

    const before = significant_previous(tokens, cursor) orelse return false;

    return tokens[before].is_punctuation(.dot);
}

fn skip_cast_or_type_tokens(
    context: *const Context,
    tokens: []const Token,
    cursor: usize,
    text: []const u8,
) ?usize {
    assert(cursor < tokens.len);
    assert(text.len > 0);

    const next = cursor + 1;

    assert(next <= tokens.len);

    if (context.front.language == .zig) {
        if (scan.word_in(&zig_leading_type_calls, text)) {
            if (leading_type_comma(tokens, cursor)) |comma| {
                const after = comma + 1;

                assert(after <= tokens.len);

                return after;
            }
        }

        if (std.mem.startsWith(u8, text, "@")) return next;
    }

    if (context.front.language == .odin) {
        if (odin_cast_word(text)) {
            if (odin_cast_close(tokens, cursor)) |close| {
                const after = close + 1;

                assert(after <= tokens.len);

                return after;
            }

            return next;
        }

        if (std.mem.eql(u8, text, "byte")) return next;
    }

    if (context.front.language == .rust) {
        if (std.mem.eql(u8, text, "as")) return skip_rust_cast_type(context, tokens, next);
    }

    if (word_is_cast(context, text)) return next;
    if (support.is_primitive_type(context, text)) return next;
    if (number_types.converts(context, tokens[cursor])) return next;
    return null;
}

fn odin_cast_close(tokens: []const Token, cursor: usize) ?usize {
    assert(cursor < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    const open = next_significant(tokens, cursor + 1) orelse return null;
    if (!tokens[open].is_punctuation(.paren_open)) return null;
    return matching_paren_close(tokens, open);
}

fn skip_rust_cast_type(context: *const Context, tokens: []const Token, start: usize) usize {
    assert(start <= tokens.len);
    assert(tokens.len <= context.tokens.len);

    var cursor = start;
    var angle_depth: u32 = 0;

    for (0..tokens.len - start) |_| {
        if (cursor >= tokens.len) break;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        const text = context.text(token);

        if (std.mem.eql(u8, text, "<")) {
            angle_depth += 1;
            cursor += 1;

            continue;
        }

        if (angle_depth > 0) {
            if (std.mem.eql(u8, text, ">")) angle_depth -= 1;

            cursor += 1;

            continue;
        }

        if (token.opens_a_group()) {
            const close = matching_group_close(tokens, cursor) orelse break;

            cursor = close + 1;

            continue;
        }

        if (is_rust_cast_type_token(token, text)) {
            cursor += 1;

            continue;
        }

        break;
    }

    assert(cursor >= start);

    return cursor;
}

fn is_rust_cast_type_token(token: Token, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (token.kind == .identifier) return true;
    if (token.is_punctuation(.colon)) return true;
    return scan.word_in(&rust_cast_type_tokens, text);
}

fn is_runtime_value_token(context: *const Context, token: Token, text: []const u8) bool {
    assert(token.end() <= context.source.len);
    assert(text.len > 0);

    if (scan.word_in(&literals, text)) return false;
    if (support.is_primitive_type(context, text)) return false;

    return switch (token.kind) {
        .identifier => true,
        .keyword => |keyword| keyword == .other,
        else => false,
    };
}

fn word_is_cast(context: *const Context, text: []const u8) bool {
    assert(text.len > 0);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.grammar.cast_words) |word| {
        if (word[word.len - 1] == '*') {
            if (std.mem.startsWith(u8, text, word[0 .. word.len - 1])) return true;

            continue;
        }

        if (std.mem.eql(u8, text, word)) return true;
    }

    return false;
}

pub fn sibling_statement_previous(context: *const Context, statement: View) ?View {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    var current = statement;

    for (0..group_depth_max) |_| {
        const parent = current.parent() orelse return null;
        if (!is_label_wrapper(parent)) break;

        current = parent;
    }

    const parent = current.parent() orelse return null;
    if (!is_statement_container(parent)) return null;

    const offset_min = container_body_start(context, parent);

    for (0..current.index()) |_| {
        current = current.sibling_previous() orelse return null;
        if (current.span().offset < offset_min) return null;
        if (!node_is_comment_only(context, current)) return current;
    }

    return null;
}

fn is_label_wrapper(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .go => |held| held.kind() == .labeled_stmt,
        .odin => |held| held.kind() == .label_statement,
        else => false,
    };
}

fn is_statement_container(view: View) bool {
    assert(view.index() < view.node_count());

    if (view.category() == .block) return true;
    if (view == .odin) return view.odin.kind() == .switch_case;
    return false;
}

fn container_body_start(context: *const Context, parent: View) u32 {
    assert(parent.span().end() <= context.source.len);

    const is_case = switch (parent) {
        .go => |held| held.kind() == .case_clause or held.kind() == .comm_clause,
        .odin => |held| held.kind() == .switch_case,
        else => false,
    };

    if (!is_case) return parent.span().offset;

    const tokens = context.tokens_in(parent.span());
    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.colon)) return token.end();
    }

    return parent.span().offset;
}

fn node_is_comment_only(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens_in(node.span())) |token| {
        if (Token.is_significant(token.kind)) return false;
    }

    return true;
}

pub fn standalone_assertion_tokens(context: *const Context, statement: View) ?[]const Token {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (assert_return_value_languages.guard_condition_span(context, statement)) |span| {
        return context.tokens_in(span);
    }

    switch (statement.category()) {
        .branch,
        .condition,
        .declaration,
        .except,
        .function,
        .import,
        .lambda,
        .loop,
        .match,
        .@"return",
        .@"struct",
        .@"try",
        .assignment,
        => return null,
        else => {},
    }

    const start = context.lexer_index_from(statement.span().offset);
    const end = context.lexer_index_from(statement.span().end());

    if (start >= end) return null;
    if (end > context.tokens.len) return null;

    var first = significant_index_first(context.tokens, .{
        .end = end,
        .start = start,
    }) orelse return null;

    if (context.front.language == .python) {
        if (std.mem.eql(u8, context.text(context.tokens[first]), "assert")) {
            const range = support.assert_condition(context, first) orelse return null;

            return context.tokens[range.start..range.end];
        }
    }

    if (context.front.language == .zig) {
        if (std.mem.eql(u8, context.text(context.tokens[first]), "try")) {
            first = significant_index_first(context.tokens, .{
                .end = end,
                .start = first + 1,
            }) orelse return null;
        }
    }

    const assert_index = standalone_call_assert_index(context, .{
        .end = end,
        .first = first,
    }) orelse return null;

    const range = support.assert_arguments(context, assert_index) orelse return null;

    return context.tokens[range.start..range.end];
}

fn standalone_call_assert_index(
    context: *const Context,
    bounds: struct { end: u32, first: u32 },
) ?u32 {
    assert(bounds.first < bounds.end);
    assert(bounds.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = bounds.first;
    var ident_last: ?u32 = null;

    for (0..bounds.end - bounds.first) |_| {
        if (cursor >= bounds.end) return null;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        if (token.is_punctuation(.paren_open)) {
            const close = context.pairs.partner_of(cursor) orelse return null;
            if (close >= bounds.end) return null;

            if (!only_semicolon_after(tokens, .{ .end = bounds.end, .start = close + 1 })) {
                return null;
            }

            const candidate = ident_last orelse return null;
            if (!is_assert_token(context, candidate)) return null;
            return candidate;
        }

        if (is_callee_word_token(token)) {
            ident_last = cursor;
            cursor += 1;

            continue;
        }

        if (is_callee_separator_token(context, token)) {
            cursor += 1;

            continue;
        }

        return null;
    }

    return null;
}

fn is_callee_word_token(token: Token) bool {
    if (token.kind == .identifier) return true;
    return token.kind == .keyword;
}

fn is_callee_separator_token(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (token.is_punctuation(.dot)) return true;

    const text = context.text(token);
    if (std.mem.eql(u8, text, "::")) return true;
    return std.mem.eql(u8, text, "!");
}

fn only_semicolon_after(tokens: []const Token, bounds: struct { end: u32, start: u32 }) bool {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= tokens.len);

    for (tokens[bounds.start..bounds.end]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.semicolon)) continue;
        return false;
    }

    return true;
}

fn significant_index_first(tokens: []const Token, bounds: struct { end: u32, start: u32 }) ?u32 {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= tokens.len);

    for (bounds.start..bounds.end) |offset| {
        if (Token.is_significant(tokens[offset].kind)) return @intCast(offset);
    }

    return null;
}

fn is_assert_token(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const token = context.tokens[index];

    if (context.front.language == .zig) {
        if (std.mem.eql(u8, context.text(token), "unreachable")) return false;
    }

    if (token.is_keyword(.assert)) return true;
    return context.calls_an_expectation_alias(index);
}

pub fn assertion_mentions_value_name(
    context: *const Context,
    options: *const struct { assert_tokens: []const Token, value_tokens: []const Token },
) bool {
    assert(options.assert_tokens.len <= context.tokens.len);
    assert(options.value_tokens.len <= context.tokens.len);

    var index: usize = 0;

    for (0..options.value_tokens.len) |_| {
        if (index >= options.value_tokens.len) break;

        const token = options.value_tokens[index];

        if (!Token.is_significant(token.kind)) {
            index += 1;

            continue;
        }

        const text = context.text(token);

        if (!is_checkable_value_head(context, token, text)) {
            index += 1;

            continue;
        }

        if (significant_previous(options.value_tokens, index)) |before| {
            if (options.value_tokens[before].is_punctuation(.dot)) {
                index += 1;

                continue;
            }
        }

        var segments: [path_segment_max][]const u8 = undefined;
        const read = read_path_segments(context, options.value_tokens, index, &segments);

        if (path_read_mentioned(
            context,
            &.{ .assert_tokens = options.assert_tokens, .value_tokens = options.value_tokens },
            read.end,
            segments[0..read.count],
        )) {
            return true;
        }

        index = read.end + 1;
    }

    return false;
}

fn is_checkable_value_head(context: *const Context, token: Token, text: []const u8) bool {
    assert(token.end() <= context.source.len);
    assert(text.len > 0);

    if (!is_runtime_value_token(context, token, text)) return false;
    if (word_is_cast(context, text)) return false;

    if (context.front.language == .zig) {
        if (std.mem.startsWith(u8, text, "@")) return false;
    }

    return true;
}

fn read_path_segments(
    context: *const Context,
    tokens: []const Token,
    start: usize,
    segments: *[path_segment_max][]const u8,
) struct { count: u32, end: u32 } {
    assert(start < tokens.len);
    assert(tokens.len <= context.tokens.len);

    var count: u32 = 1;
    var end = start;

    segments[0] = context.text(tokens[start]);

    for (0..path_segment_max - 1) |_| {
        const dot = next_significant(tokens, end + 1) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) break;

        const next = next_significant(tokens, dot + 1) orelse break;
        if (tokens[next].kind != .identifier) break;

        segments[count] = context.text(tokens[next]);
        count += 1;
        end = next;
    }

    return .{ .count = count, .end = @intCast(end) };
}

fn path_read_mentioned(
    context: *const Context,
    options: *const struct { assert_tokens: []const Token, value_tokens: []const Token },
    end: usize,
    segments: []const []const u8,
) bool {
    assert(options.assert_tokens.len <= context.tokens.len);
    assert(end < options.value_tokens.len);
    assert(segments.len > 0);

    const followed_by_call = if (next_significant(options.value_tokens, end + 1)) |after|
        options.value_tokens[after].is_punctuation(.paren_open)
    else
        false;

    if (!followed_by_call) {
        if (mentions_path_tokens(context, options.assert_tokens, segments)) return true;

        if (segments.len > 1) {
            return mentions_bare_name(context, options.assert_tokens, segments[0]);
        }

        return false;
    }

    if (segments.len > 1) {
        return mentions_path_tokens(
            context,
            options.assert_tokens,
            segments[0 .. segments.len - 1],
        );
    }

    return false;
}

pub fn mentions_path_tokens(
    context: *const Context,
    tokens: []const Token,
    segments: []const []const u8,
) bool {
    assert(tokens.len <= context.tokens.len);
    assert(segments.len > 0);
    assert(segments.len <= path_segment_max);

    for (tokens, 0..) |token, index| {
        const matched = (token.kind == .identifier or token.kind == .keyword) and
            std.mem.eql(u8, context.text(token), segments[0]);

        if (!matched) continue;
        if (preceded_by_member_separator(context, tokens, index)) continue;

        const end = match_tail(context, tokens, index, segments) orelse continue;

        if (next_significant(tokens, end + 1)) |after| {
            if (tokens[after].is_punctuation(.paren_open)) continue;
            if (tokens[after].is_punctuation(.assign)) continue;
        }

        return true;
    }

    return false;
}

fn mentions_bare_name(context: *const Context, tokens: []const Token, name: []const u8) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    for (tokens, 0..) |token, index| {
        const matched = (token.kind == .identifier or token.kind == .keyword) and
            std.mem.eql(u8, context.text(token), name);

        if (!matched) continue;
        if (preceded_by_member_separator(context, tokens, index)) continue;

        if (next_significant(tokens, index + 1)) |after| {
            if (tokens[after].is_punctuation(.dot)) continue;
            if (tokens[after].is_punctuation(.paren_open)) continue;
            if (tokens[after].is_punctuation(.assign)) continue;
        }

        return true;
    }

    return false;
}

fn preceded_by_member_separator(context: *const Context, tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);
    assert(tokens.len <= context.tokens.len);

    const before = significant_previous(tokens, index) orelse return false;
    if (tokens[before].is_punctuation(.dot)) return true;
    if (context.front.language != .rust) return false;
    if (tokens[before].is_punctuation(.colon)) return true;
    return std.mem.eql(u8, context.text(tokens[before]), "::");
}

fn match_tail(
    context: *const Context,
    tokens: []const Token,
    first: usize,
    segments: []const []const u8,
) ?usize {
    assert(first < tokens.len);
    assert(segments.len > 0);

    var cursor = first;

    for (segments[1..]) |segment| {
        const dot = next_significant(tokens, cursor + 1) orelse return null;
        if (!tokens[dot].is_punctuation(.dot)) return null;

        const next = next_significant(tokens, dot + 1) orelse return null;
        if (tokens[next].kind != .identifier) return null;
        if (!std.mem.eql(u8, context.text(tokens[next]), segment)) return null;

        cursor = next;
    }

    assert(cursor >= first);

    return cursor;
}

fn peel_postfix_before(context: *const Context, value: []const Token, last: usize) usize {
    assert(last < value.len);
    assert(value.len <= context.tokens.len);

    var cursor = last;

    for (0..postfix_count_max) |_| {
        if (cursor == 0) break;

        if (value[cursor].kind == .number) {
            const dot = significant_previous(value, cursor) orelse break;
            if (!value[dot].is_punctuation(.dot)) break;

            cursor = significant_previous(value, dot) orelse break;

            continue;
        }

        if (!scan.word_in(&postfix_operators, context.text(value[cursor]))) {
            if (!closes_a_postfix(context, value, cursor)) break;
        }

        cursor = significant_previous(value, cursor) orelse break;

        if (cursor > 0) {
            if (support.starts_a_force_unwrap(context, value, cursor)) {
                cursor = significant_previous(value, cursor) orelse break;
            }
        }
    }

    assert(cursor <= last);

    return cursor;
}

fn enclosing_paren_open(value: []const Token, index: usize) ?usize {
    assert(index < value.len);
    assert(value.len <= std.math.maxInt(u32));

    var cursor = index;
    var depth: u32 = 0;

    for (0..index) |_| {
        const token = value[cursor - 1];

        if (token.closes_a_group_or_block()) depth += 1;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) {
                if (!token.is_punctuation(.paren_open)) return null;

                const open = cursor - 1;

                assert(open < index);

                return open;
            }

            depth -= 1;
        }

        cursor -= 1;
    }

    return null;
}

fn matching_paren_close(value: []const Token, open: usize) ?usize {
    assert(open < value.len);
    assert(value[open].is_punctuation(.paren_open));

    return matching_group_close(value, open);
}

fn matching_group_close(value: []const Token, open: usize) ?usize {
    assert(open < value.len);
    assert(value[open].opens_a_group());

    var depth: u32 = 0;

    for (value[open..], open..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;

        if (token.closes_a_group_or_block()) {
            if (depth == 0) return null;

            depth -= 1;

            if (depth == 0) return position;
        }
    }

    return null;
}

fn group_opener(value: []const Token, close: usize) ?usize {
    assert(close < value.len);
    assert(value[close].closes_a_group());

    var depth: u32 = 0;
    var cursor = close;

    for (0..close + 1) |_| {
        const token = value[cursor];

        if (token.closes_a_group()) depth += 1;
        if (token.opens_a_group()) depth -= 1;
        if (depth == 0) return cursor;
        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}

fn leading_type_comma(tokens: []const Token, cursor: usize) ?usize {
    assert(cursor < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (cursor + 1 >= tokens.len) return null;
    if (!tokens[cursor + 1].is_punctuation(.paren_open)) return null;

    const close = matching_paren_close(tokens, cursor + 1) orelse return null;
    var depth: u32 = 0;

    for (tokens[cursor + 2 .. close], cursor + 2..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth != 0) continue;
        if (token.is_punctuation(.comma)) return position;
    }

    return null;
}

pub fn significant_previous(tokens: []const Token, index: usize) ?usize {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < index);

            return cursor;
        }
    }

    return null;
}

fn next_significant(tokens: []const Token, start: usize) ?usize {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[start..], start..) |token, position| {
        if (Token.is_significant(token.kind)) return position;
    }

    return null;
}
