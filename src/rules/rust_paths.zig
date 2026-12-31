const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const stream = scylla.stream;
const Context = @import("context.zig");
const Token = scylla.Token;
const angle_step_max: u32 = 256;
const binder_word = "for";
const operand_prefixes = [_][]const u8{ "!", "&", "&&", "'", "*", "-", "|", "||" };
const path_keywords = [_][]const u8{ "Self", "crate", "self", "super" };
const path_step_max: u32 = 64;

pub fn angle_close(
    context: *const Context,
    options: struct { open: u32, until: u32 },
) ?u32 {
    assert(context.front.language == .rust);
    assert(options.open < options.until);

    var depth = angle_opens(context, options.open);
    if (depth == 0) return null;

    var cursor = options.open;

    const close = for (0..angle_step_max) |_| {
        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = options.until },
        ) orelse return null;

        const token = context.tokens[cursor];
        if (!shapes_an_angle_list(context, token)) continue;
        if (token.is_punctuation(.semicolon)) return null;

        const closes = angle_closes(context, cursor);
        if (closes >= depth) break cursor;

        depth = depth - closes + angle_opens(context, cursor);

        if (!token.opens_a_group_or_block()) continue;

        cursor = context.pairs.partner_of(cursor) orelse return null;
    } else return null;

    assert(close > options.open);
    assert(close < options.until);

    const before = context.significant_before(options.open) orelse return null;
    if (context.is_path_separator(context.tokens[before])) return close;
    if (std.mem.eql(u8, context.text(context.tokens[before]), binder_word)) return close;

    const after = context.significant_after(close) orelse return close;

    assert(after > close);

    if (begins_an_operand(context, after)) return null;
    return close;
}

pub fn angle_open(context: *const Context, close: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(close < context.tokens.len);

    var depth = angle_closes(context, close);
    if (depth == 0) return null;

    var cursor = close;

    for (0..angle_step_max) |_| {
        cursor = context.significant_before(cursor) orelse return null;

        const token = context.tokens[cursor];
        if (token.is_punctuation(.semicolon)) return null;
        if (token.opens_a_group_or_block()) return null;

        const opens = angle_opens(context, cursor);
        if (opens >= depth) return cursor;

        depth = depth - opens + angle_closes(context, cursor);

        if (!token.closes_a_group_or_block()) continue;

        cursor = context.pairs.open_of(cursor) orelse return null;
    }

    return null;
}

pub fn angle_opens(context: *const Context, index: u32) u32 {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);
    if (std.mem.eql(u8, text, "<")) return 1;
    if (std.mem.eql(u8, text, "<<")) return 2;
    return 0;
}

pub fn path_start(context: *const Context, options: struct { first: u32, open: u32 }) ?u32 {
    assert(context.front.language == .rust);
    assert(options.first <= options.open);

    var cursor = options.open;
    var start: ?u32 = null;

    for (0..path_step_max) |_| {
        var last = context.significant_before(cursor) orelse break;

        if (turbofish_start(context, last)) |separator| {
            last = context.significant_before(separator) orelse break;
        }

        if (last < options.first) break;
        if (!names_a_segment(context, last)) break;

        start = last;
        cursor = context.significant_before(last) orelse break;

        if (cursor < options.first) break;
        if (!context.is_path_separator(context.tokens[cursor])) break;
    }

    return start;
}

pub fn turbofish_start(context: *const Context, close: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(close < context.tokens.len);

    const open = angle_open(context, close) orelse return null;
    const after = context.significant_after(close) orelse return null;
    const continues = context.tokens[after].is_punctuation(.paren_open) or
        context.is_path_separator(context.tokens[after]);
    if (!continues) return null;

    const separator = context.significant_before(open) orelse return null;

    assert(separator < close);

    if (!context.is_path_separator(context.tokens[separator])) return null;
    return separator;
}

fn angle_closes(context: *const Context, index: u32) u32 {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);
    if (std.mem.eql(u8, text, ">")) return 1;
    if (std.mem.eql(u8, text, ">>")) return 2;
    return 0;
}

fn begins_an_operand(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    return switch (token.kind) {
        .identifier, .keyword, .number, .string => true,
        .punctuation => token.opens_a_group() or
            scan.word_in(&operand_prefixes, context.text(token)),
        .block_end, .block_start, .comment, .newline => false,
    };
}

fn names_a_segment(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind == .identifier) return true;
    return scan.word_in(&path_keywords, context.text(token));
}

fn shapes_an_angle_list(context: *const Context, token: Token) bool {
    assert(context.front.language == .rust);
    assert(token.end() <= context.source.len);

    if (token.length == 0) return false;

    return switch (context.source[token.offset]) {
        '(', ';', '<', '>', '[', '{' => true,
        else => false,
    };
}
