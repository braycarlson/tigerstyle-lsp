const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("support.zig");
const Category = scylla.View.Category;
const Context = @import("context.zig");
const Frame = @import("frame.zig");
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
pub const DivisionNames = @import("control/division_names.zig");
pub const StandingChecks = @import("control/standing_checks.zig");
pub const assert_implication = @import("control/assert_implication.zig");
pub const bounded_loops = @import("control/bounded_loops.zig");
pub const division_intent = @import("control/division_intent.zig");
pub const else_if_chain = @import("control/else_if_chain.zig");
pub const else_if_final_else = @import("control/else_if_final_else.zig");
pub const if_braces = @import("control/if_braces.zig");
pub const no_compound_condition = @import("control/no_compound_condition.zig");
pub const no_goto = @import("control/no_goto.zig");
pub const positive_invariants = @import("control/positive_invariants.zig");
pub const run_to_completion = @import("control/run_to_completion.zig");
pub const split_compound_assert = @import("control/split_compound_assert.zig");
pub const trivial_assert = @import("control/trivial_assert.zig");

const Group = struct {
    closed: u32,
    open: u32,
};

const arm_word = "=>";
const async_word = "async";
pub const body_word = "do";
const capture_marker = "|";
const case_word = "case";
const for_word = "for";
const keyword_categories = [_]Category{ .branch, .loop, .match, .@"try" };
const lifetime_quote = "'";
const ternary_mark = "?";

const infix_words = [_][]const u8{
    "and",
    "as",
    "catch",
    "in",
    "instanceof",
    "is",
    "not",
    "of",
    "or",
    "orelse",
    "xor",
};

pub fn condition_of(context: *const Context, index: u32) TokenRange {
    assert(index < context.tokens.len);

    const header = header_range(context, index);
    const raw = clauses_within(context, header) orelse
        init_condition_within(context, index, header) orelse header;
    const condition = unwrap_groups(context, raw);

    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    return condition;
}

fn init_condition_within(
    context: *const Context,
    index: u32,
    header: TokenRange,
) ?TokenRange {
    assert(index < context.tokens.len);
    assert(header.start <= header.end);
    assert(header.end <= context.tokens.len);

    if (context.front.language != .go) {
        if (context.front.language != .odin) return null;
    }

    const keyword = context.tokens[index];

    if (!keyword.is_keyword(.branch)) {
        if (!keyword.is_keyword(.match)) return null;
    }

    const separator = separator_within(context, header) orelse return null;

    assert(separator >= header.start);
    assert(separator < header.end);

    return .{ .end = header.end, .start = separator + 1 };
}

fn unwrap_groups(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = range;

    for (0..32) |_| {
        const open = significant_after(context, current.start) orelse break;
        if (open >= current.end) break;
        if (!context.tokens[open].is_punctuation(.paren_open)) break;

        const close = context.pairs.partner_of(open) orelse break;
        if (close >= current.end) break;

        if (significant_after(context, close + 1)) |after| {
            if (after < current.end) break;
        }

        current = .{ .end = close, .start = open + 1 };
    }

    return current;
}

pub fn clauses(context: *const Context, index: u32) ?TokenRange {
    assert(index <= context.tokens.len);

    const header = header_range(context, index);

    assert(header.start <= header.end);
    assert(header.end <= context.tokens.len);

    return clauses_within(context, header);
}

pub fn header_range(context: *const Context, index: u32) TokenRange {
    assert(index < context.tokens.len);

    if (header_group(context, index)) |group| {
        return .{ .end = group.closed, .start = group.open + 1 };
    }

    const start = index + 1;

    if (is_case_keyword(context, index)) {
        const end = case_header_end(context, start);

        assert(start <= end);

        return .{ .end = end, .start = start };
    }

    const end = header_end_in_tree(context, index) orelse header_end(context, start);
    const header: TokenRange = .{ .end = end, .start = start };

    assert(start <= end);

    if (!context.conventions.handlers_end_with_colon) return header;

    const colon = header_colon(context, header) orelse return header;

    assert(colon < end);

    return .{ .end = colon, .start = start };
}

fn case_header_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    var depth: u32 = 0;
    var ternary_depth: u32 = 0;

    for (context.tokens[start..], start..) |token, offset| {
        if (opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (closes_a_nesting(context, token)) {
            if (depth == 0) return @intCast(offset);

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.is_punctuation(.other)) {
            if (std.mem.eql(u8, context.text(token), ternary_mark)) ternary_depth += 1;

            continue;
        }

        if (!token.is_punctuation(.colon)) continue;
        if (token.length != 1) continue;

        if (ternary_depth > 0) {
            ternary_depth -= 1;

            continue;
        }

        const end: u32 = @intCast(offset);

        assert(end >= start);

        return end;
    }

    return @intCast(context.tokens.len);
}

pub fn header_colon(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var ternary_depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (opens_a_nesting(context, token)) depth += 1;
        if (closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;

        if (token.is_punctuation(.other)) {
            if (std.mem.eql(u8, context.text(token), ternary_mark)) ternary_depth += 1;

            continue;
        }

        if (!token.is_punctuation(.colon)) continue;
        if (token.length != 1) continue;

        if (ternary_depth > 0) {
            ternary_depth -= 1;

            continue;
        }

        return @intCast(offset);
    }

    return null;
}

pub fn header_group(context: *const Context, index: u32) ?Group {
    assert(index < context.tokens.len);

    const open = significant_after(context, index + 1) orelse return null;
    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const closed = context.pairs.partner_of(open) orelse return null;
    const group: Group = .{ .closed = closed, .open = open };

    assert(closed > open);

    if (parenthesises_headers(context)) {
        if (!is_case_keyword(context, index)) return group;
    }

    const after = significant_after(context, closed + 1) orelse return group;
    if (header_stop(context, index)) |stop| return if (after == stop) group else null;
    if (continues_the_header(context, context.tokens[after])) return null;
    return group;
}

fn is_case_keyword(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind != .keyword) return false;

    const matched = std.mem.eql(u8, context.text(token), case_word);

    if (matched) assert(token.length == case_word.len);

    return matched;
}

pub fn header_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    const end: u32 = end: {
        var depth: u32 = 0;

        for (context.tokens[start..], start..) |token, offset| {
            if (token.opens_a_group()) depth += 1;

            if (token.closes_a_group()) {
                if (depth == 0) break :end @intCast(offset);

                depth -= 1;
            }

            if (closes_the_header(context, token, depth)) break :end @intCast(offset);
            if (depth > 0) continue;

            const at: u32 = @intCast(offset);
            if (opens_comprehension_clause(context, at)) break :end at;
            if (is_body_word(context, token)) break :end at + 1;
        }

        break :end @intCast(context.tokens.len);
    };

    assert(end >= start);
    assert(end <= context.tokens.len);

    return end;
}

fn header_end_in_tree(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const stop = header_stop(context, index) orelse return null;

    assert(stop > index);

    return if (is_body_word(context, context.tokens[stop])) stop + 1 else stop;
}

fn header_stop(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const keyword = context.tokens[index];
    const holder = header_holder(context, index) orelse return null;
    const body = block_after_the_header(holder);
    var positions = holder.positions();
    var is_owned = false;

    for (0..positions.remaining) |_| {
        const token = context.front_token(positions.next() orelse break);

        if (token.offset <= keyword.offset) {
            if (token.offset == keyword.offset) is_owned = true;

            continue;
        }

        if (!is_owned) return null;

        if (body) |block| {
            if (token.offset > block.span().offset) break;
        }

        if (stops_the_header(context, token)) return context.lexer_index_at(token.offset);
    }

    if (!is_owned) return null;
    return context.lexer_index_at((body orelse return null).span().offset);
}

fn block_after_the_header(holder: View) ?View {
    assert(holder.index() < holder.node_count());

    return switch (holder) {
        .rust => |held| .{ .rust = held.child_first_of(.block) orelse return null },
        else => holder.child_first_of(.block),
    };
}

fn header_holder(context: *const Context, index: u32) ?View {
    assert(index < context.tokens.len);

    switch (context.front.language) {
        .go, .odin, .rust => {},
        .css, .javascript, .markup, .python, .typescript, .zig => return null,
    }

    const keyword = switch (context.tokens[index].kind) {
        .keyword => |keyword| keyword,
        else => return null,
    };

    const category: Category = switch (keyword) {
        .branch => .branch,
        .loop, .loop_unbounded => .loop,
        .match => .match,
        else => return null,
    };

    return context.front.enclosing(category, context.tokens[index].offset);
}

pub fn compound_operator(context: *const Context, condition: TokenRange) ?u32 {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[condition.start..condition.end], condition.start..) |token, offset| {
        if (opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.ampersand_double)) return @intCast(offset);
        if (token.is_punctuation(.bar_double)) return @intCast(offset);
    }

    return null;
}

pub fn top_level_punctuation(
    context: *const Context,
    range: TokenRange,
    wanted: Token.Punctuation,
) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);
    assert(wanted != .paren_open);
    assert(wanted != .bracket_open);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (opens_a_nesting(context, token)) depth += 1;
        if (closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(wanted)) return @intCast(offset);
    }

    return null;
}

pub fn opens_a_nesting(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.opens_a_group_or_block()) return true;
    if (token.kind != .string) return false;

    const quotes = support.quotes_of(context.front.language) orelse return false;
    return quotes.opens(token);
}

pub fn closes_a_nesting(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.closes_a_group_or_block()) return true;
    if (token.kind != .string) return false;

    const quotes = support.quotes_of(context.front.language) orelse return false;
    return quotes.closes(token);
}

pub fn keyword_frame(context: *const Context, index: u32) ?Frame {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;

    const view = keyword_view(context, offset) orelse labelled_view(context, index) orelse
        return null;

    assert(view.span().end() <= context.source.len);

    return Frame.of(context, view);
}

pub fn opens_a_do_loop(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!token.is_keyword(.loop)) return false;

    const opens = std.mem.eql(u8, context.text(token), body_word);

    if (opens) assert(token.length == body_word.len);

    return opens;
}

pub fn captures(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!token.is_punctuation(.other)) return false;

    const captured = std.mem.eql(u8, context.text(token), capture_marker);

    if (captured) assert(token.length == capture_marker.len);

    return captured;
}

pub fn significant_after(context: *const Context, start: u32) ?u32 {
    assert(start <= context.tokens.len);

    const end: u32 = @intCast(context.tokens.len);

    const found = stream.significant_next(
        context.tokens,
        .{ .from = start, .until = end },
    ) orelse return null;

    assert(found >= start);
    assert(found < end);
    assert(Token.is_significant(context.tokens[found].kind));

    return found;
}

fn clauses_within(context: *const Context, header: TokenRange) ?TokenRange {
    assert(header.start <= header.end);
    assert(header.end <= context.tokens.len);

    const first = separator_within(context, header) orelse return null;
    const start = first + 1;
    const end = separator_within(context, .{ .end = header.end, .start = start }) orelse
        return null;

    assert(start <= end);

    return .{ .end = end, .start = start };
}

fn closes_the_header(context: *const Context, token: Token, depth: u32) bool {
    assert(token.end() <= context.source.len);

    if (depth > 0) return false;

    const closes = switch (token.kind) {
        .block_end, .block_start, .newline => true,
        .keyword => |keyword| keyword == .branch_else,
        .punctuation => |punctuation| punctuation == .other and
            std.mem.eql(u8, context.text(token), arm_word),
        .comment, .identifier, .number, .string => false,
    };

    if (closes) assert(token.kind != .comment);

    return closes;
}

fn opens_comprehension_clause(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    if (context.front.language != .python) return false;

    const token = context.tokens[index];
    if (token.is_keyword(.branch)) return true;
    if (token.is_keyword(.loop)) return std.mem.eql(u8, context.text(token), for_word);
    if (token.kind != .keyword) return false;
    if (!std.mem.eql(u8, context.text(token), async_word)) return false;

    const next = significant_after(context, index + 1) orelse return false;

    assert(next > index);

    const follower = context.tokens[next];
    if (!follower.is_keyword(.loop)) return false;
    return std.mem.eql(u8, context.text(follower), for_word);
}

fn continues_the_header(context: *const Context, next: Token) bool {
    assert(Token.is_significant(next.kind));

    const continues = switch (next.kind) {
        .keyword => |keyword| keyword == .other and
            scan.word_in(&infix_words, context.text(next)),
        .punctuation => |punctuation| switch (punctuation) {
            .ampersand,
            .ampersand_double,
            .bar_double,
            .bracket_open,
            .comma,
            .dot,
            .equal,
            .greater,
            .greater_equal,
            .less,
            .less_equal,
            .not_equal,
            .paren_open,
            .semicolon,
            .slash,
            .star,
            => true,
            .bang => std.mem.eql(u8, context.text(next), "not"),
            .other => true,
            else => false,
        },
        .block_end, .block_start, .comment, .identifier, .newline, .number, .string => false,
    };

    if (continues) assert(next.kind != .identifier);

    return continues;
}

fn is_body_word(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), body_word);
}

fn keyword_view(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    for (keyword_categories) |category| {
        const view = context.view_at(category, offset) orelse continue;

        assert(view.category() == category);

        return view;
    }

    return null;
}

fn labelled_view(context: *const Context, index: u32) ?View {
    assert(index < context.tokens.len);

    if (index < 2) return null;
    if (!context.tokens[index - 1].is_punctuation(.colon)) return null;

    const label = context.tokens[index - 2];
    if (label.kind != .identifier) return null;

    assert(label.offset < context.tokens[index].offset);

    return keyword_view(context, label.offset) orelse quoted_view(context, index - 2);
}

fn parenthesises_headers(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));

    return switch (context.front.language) {
        .javascript, .typescript, .zig => true,
        .css, .go, .markup, .odin, .python, .rust => false,
    };
}

fn separator_within(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const ends_at_a_line = context.front.language == .go;
    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (opens_a_nesting(context, token)) depth += 1;
        if (closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.semicolon)) return @intCast(offset);
        if (token.kind != .newline) continue;
        if (ends_at_a_line) return @intCast(offset);
    }

    return null;
}

fn stops_the_header(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (is_body_word(context, token)) return true;

    return switch (token.kind) {
        .block_start => true,
        .keyword => |keyword| keyword == .branch_else,
        .punctuation => |punctuation| punctuation == .other and
            std.mem.eql(u8, context.text(token), arm_word),
        else => false,
    };
}

fn quoted_view(context: *const Context, label: u32) ?View {
    assert(label < context.tokens.len);

    if (label == 0) return null;

    const quote = context.tokens[label - 1];
    if (quote.end() != context.tokens[label].offset) return null;
    if (!std.mem.eql(u8, context.text(quote), lifetime_quote)) return null;

    assert(quote.length == lifetime_quote.len);

    return keyword_view(context, quote.offset);
}
