const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const type_places = @import("type_places.zig");
const value_places = @import("value_places.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const scan = scylla.scan;
pub const Action = enum { arithmetic, cast, choice, comprehension, conditional, division, fixed };
pub const Arms = struct { first: TokenRange, second: TokenRange };

pub const Operator = struct {
    action: Action,
    index: u32,
    rank: u8,
};

pub const Scan = struct {
    context: *const Context,
    cursor: u32,
    end: u32,
    start: u32,
    spent: *u32,

    pub fn next(held: *Scan) ?u32 {
        assert(held.start <= held.end);
        assert(held.end <= held.context.tokens.len);

        if (held.cursor >= held.end) return null;
        if (held.spent.* >= token_count_max) return null;

        const index = held.cursor;

        held.cursor = past_type_arguments(
            held.context,
            value_places.past_group(held.context, index),
            .{ .end = held.end, .start = held.start },
        );

        held.spent.* += 1;

        return index;
    }

    pub fn over(context: *const Context, range: TokenRange, spent: *u32) Scan {
        assert(range.start <= range.end);
        assert(range.end <= context.tokens.len);

        return .{
            .context = context,
            .cursor = past_type_arguments(context, range.start, range),
            .end = range.end,
            .spent = spent,
            .start = range.start,
        };
    }
};

const Mark = struct { action: Action, rank: u8 };
pub const rank_max: u8 = 8;
pub const token_count_max: u32 = 4096;
const operand_closers = [_][]const u8{ "!", "++", "--", ".*", "?", "^" };

const operator_words = [_][]const u8{
    "and",
    "as",
    "catch",
    "else",
    "if",
    "in",
    "instanceof",
    "is",
    "not",
    "not_in",
    "or",
    "or_else",
    "orelse",
    "satisfies",
    "when",
};

const python_test_words = [_][]const u8{ "in", "is", "not" };
const range_marks = [_][]const u8{ "..", "...", "..<", "..=" };

pub fn arms_of(context: *const Context, range: TokenRange, spent: *u32) ?Arms {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var held: Scan = .over(context, range, spent);
    var opened: ?u32 = null;

    for (range.start..range.end) |_| {
        const index = held.next() orelse return null;
        const text = context.text(context.tokens[index]);

        if (opens_a_choice(context.front.language, text)) {
            if (opened == null) opened = index;

            depth += 1;
        }

        const divides = depth > 0 and divides_a_choice(text);
        if (!divides) continue;

        depth -= 1;

        if (depth > 0) continue;

        const test_start = opened.?;
        const by_word = std.ascii.isAlphabetic(context.text(context.tokens[test_start])[0]);

        const first: TokenRange = if (by_word)
            .{ .end = test_start, .start = range.start }
        else
            .{ .end = index, .start = test_start + 1 };

        return .{ .first = first, .second = .{ .end = range.end, .start = index + 1 } };
    }

    return null;
}

pub fn ranked_in(
    context: *const Context,
    operands: struct { range: TokenRange, rank: u8 },
    spent: *u32,
) ?u32 {
    assert(operands.range.start <= operands.range.end);
    assert(operands.range.end <= context.tokens.len);

    var held: Scan = .over(context, operands.range, spent);

    for (operands.range.start..operands.range.end) |_| {
        const index = held.next() orelse return null;

        const mark = mark_at(context, .{
            .index = index,
            .start = operands.range.start,
        }) orelse continue;

        if (mark.rank == operands.rank) return index;
    }

    return null;
}

pub fn weakest_in(context: *const Context, range: TokenRange, spent: *u32) ?Operator {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var held: Scan = .over(context, range, spent);
    var weakest: ?Operator = null;

    for (range.start..range.end) |_| {
        const index = held.next() orelse break;
        const mark = mark_at(context, .{ .index = index, .start = range.start }) orelse continue;

        const replaces = if (weakest) |found|
            mark.rank < found.rank or (mark.rank == found.rank and decides(mark.action))
        else
            true;

        if (replaces) weakest = .{ .action = mark.action, .index = index, .rank = mark.rank };
    }

    if (weakest) |found| assert(found.rank <= rank_max);

    return weakest;
}

fn decides(action: Action) bool {
    return switch (action) {
        .cast, .division, .fixed => true,
        .arithmetic, .choice, .comprehension, .conditional => false,
    };
}

fn divides_a_choice(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    return std.mem.eql(u8, text, ":") or std.mem.eql(u8, text, "else");
}

fn ends_an_operand(context: *const Context, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    if (token.closes_a_group_or_block()) return true;

    return switch (token.kind) {
        .identifier, .number, .string => true,
        .punctuation => scan.word_in(&operand_closers, context.text(token)),
        else => std.ascii.isAlphabetic(context.text(token)[0]) and
            !scan.word_in(&operator_words, context.text(token)),
    };
}

fn is_script(language: Language) bool {
    return switch (language) {
        .javascript, .typescript => true,
        .css, .go, .markup, .odin, .python, .rust, .zig => false,
    };
}

fn logical_mark(language: Language, text: []const u8) Mark {
    assert(text.len > 0);
    assert(text[0] == '&' or text[0] == '|');

    const joins = text.len == 2 and text[0] == text[1];
    if (!joins) return .{ .action = .fixed, .rank = 3 };
    if (is_script(language)) return .{ .action = .choice, .rank = 2 };
    return .{ .action = .fixed, .rank = 1 };
}

fn mark_at(context: *const Context, bounds: struct { index: u32, start: u32 }) ?Mark {
    assert(bounds.start <= bounds.index);
    assert(bounds.index < context.tokens.len);

    const token = context.tokens[bounds.index];

    switch (token.kind) {
        .comment, .newline, .number, .string => return null,
        .block_end, .block_start, .identifier, .keyword, .punctuation => {},
    }

    const text = context.text(token);
    if (text.len == 0) return null;

    const before = context.significant_before(bounds.index);
    const leads = if (before) |held| held < bounds.start else true;

    if (!leads) {
        if (context.tokens[before.?].is_punctuation(.dot)) return null;
    }

    if (std.ascii.isAlphabetic(text[0])) return word_mark(context.front.language, text, leads);
    if (leads) return null;
    if (!ends_an_operand(context, context.tokens[before.?])) return null;
    return symbol_mark(context.front.language, text);
}

fn odin_mark(text: []const u8) ?Mark {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "if")) return .{ .action = .conditional, .rank = 1 };
    if (std.mem.eql(u8, text, "when")) return .{ .action = .conditional, .rank = 1 };
    if (std.mem.eql(u8, text, "or_else")) return .{ .action = .choice, .rank = 2 };
    if (std.mem.eql(u8, text, "in")) return .{ .action = .fixed, .rank = 3 };
    if (std.mem.eql(u8, text, "not_in")) return .{ .action = .fixed, .rank = 3 };
    return null;
}

fn opens_a_choice(language: Language, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    return switch (language) {
        .css, .go, .markup, .rust, .zig => false,
        .javascript, .typescript => std.mem.eql(u8, text, "?"),
        .odin => std.mem.eql(u8, text, "?") or
            std.mem.eql(u8, text, "if") or
            std.mem.eql(u8, text, "when"),
        .python => std.mem.eql(u8, text, "if"),
    };
}

fn past_type_arguments(context: *const Context, index: u32, range: TokenRange) u32 {
    assert(range.start <= index);
    assert(range.end <= context.tokens.len);

    if (index >= range.end) return index;
    if (!std.mem.eql(u8, context.text(context.tokens[index]), "<")) return index;

    const close = type_places.angle_close(context, .{
        .end = range.end,
        .open = index,
    }) orelse return index;

    switch (context.front.language) {
        .css, .go, .javascript, .markup, .odin, .python, .zig => return index,
        .rust => {
            const follows_a_path = index > range.start and
                context.is_path_separator(context.tokens[index - 1]);

            if (!follows_a_path) {
                if (index > range.start) return index;
            }
        },
        .typescript => {
            if (close + 1 >= range.end) return index;
            if (!context.tokens[close + 1].is_punctuation(.paren_open)) return index;
            if (context.pairs.type_arguments_end(index) != close) return index;
        },
    }

    assert(close >= index);

    return close + 1;
}

fn python_mark(text: []const u8) ?Mark {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "lambda")) return .{ .action = .fixed, .rank = 0 };
    if (std.mem.eql(u8, text, "for")) return .{ .action = .comprehension, .rank = 0 };
    if (std.mem.eql(u8, text, "if")) return .{ .action = .conditional, .rank = 1 };
    if (std.mem.eql(u8, text, "and")) return .{ .action = .choice, .rank = 2 };
    if (std.mem.eql(u8, text, "or")) return .{ .action = .choice, .rank = 2 };
    if (scan.word_in(&python_test_words, text)) return .{ .action = .fixed, .rank = 3 };
    return null;
}

fn question_mark(language: Language, text: []const u8) ?Mark {
    assert(text.len > 0);
    assert(text[0] == '?');

    const chooses = is_script(language) or language == .odin;
    if (!chooses) return null;
    if (text.len == 1) return .{ .action = .conditional, .rank = 1 };
    if (std.mem.eql(u8, text, "??")) return .{ .action = .choice, .rank = 2 };
    return null;
}

fn script_mark(text: []const u8) ?Mark {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "as")) return .{ .action = .cast, .rank = 3 };
    if (std.mem.eql(u8, text, "in")) return .{ .action = .fixed, .rank = 3 };
    if (std.mem.eql(u8, text, "instanceof")) return .{ .action = .fixed, .rank = 3 };
    if (std.mem.eql(u8, text, "satisfies")) return .{ .action = .choice, .rank = 3 };
    return null;
}

fn symbol_mark(language: Language, text: []const u8) ?Mark {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (scan.word_in(&range_marks, text)) return .{ .action = .fixed, .rank = 0 };

    return switch (text[0]) {
        '%', '*' => .{ .action = .arithmetic, .rank = if (text.len > 1) 7 else 6 },
        '+', '-' => joined: {
            if (std.mem.eql(u8, text, "++")) break :joined null;
            if (std.mem.eql(u8, text, "--")) break :joined null;
            if (std.mem.eql(u8, text, "->")) break :joined null;

            break :joined .{ .action = .arithmetic, .rank = 5 };
        },
        ',' => .{ .action = .choice, .rank = 0 },
        '/' => .{ .action = if (text.len == 1) .division else .arithmetic, .rank = 6 },
        '<', '=', '>', '~' => .{ .action = .fixed, .rank = 3 },
        '^' => if (language == .odin) null else .{ .action = .fixed, .rank = 3 },
        '!' => if (text.len == 1) null else .{ .action = .fixed, .rank = 3 },
        '&', '|' => logical_mark(language, text),
        '?' => question_mark(language, text),
        else => null,
    };
}

fn word_mark(language: Language, text: []const u8, leads: bool) ?Mark {
    assert(text.len > 0);
    assert(std.ascii.isAlphabetic(text[0]));

    return switch (language) {
        .css, .go, .markup => null,
        .javascript, .typescript => if (leads) null else script_mark(text),
        .odin => if (leads) null else odin_mark(text),
        .python => python_mark(text),
        .rust => if (std.mem.eql(u8, text, "as")) .{ .action = .cast, .rank = 8 } else null,
        .zig => if (leads) null else zig_mark(text),
    };
}

fn zig_mark(text: []const u8) ?Mark {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "and")) return .{ .action = .fixed, .rank = 1 };
    if (std.mem.eql(u8, text, "or")) return .{ .action = .fixed, .rank = 1 };
    if (std.mem.eql(u8, text, "catch")) return .{ .action = .choice, .rank = 2 };
    if (std.mem.eql(u8, text, "orelse")) return .{ .action = .choice, .rank = 2 };
    return null;
}
