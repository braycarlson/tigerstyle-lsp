const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Span = scylla.Span;
const Token = scylla.Token;

pub const Text = struct {
    source: []const u8,
    tokens: []const Token,

    fn at(text: *const Text, index: u32) []const u8 {
        assert(index < text.tokens.len);

        const token = text.tokens[index];

        assert(token.end() <= text.source.len);

        return text.source[token.offset..token.end()];
    }
};

pub const Region = struct {
    masked: bool,
    reduced: bool,
    shift: ?Tail,
    span: Span,
};

const Side = struct {
    index: u32,
    masked: bool,
    reduced: bool,
};

pub const Tail = struct {
    first: u32,
    last: u32,
};

const closers = [_][]const u8{ ")", ",", "..", ":", ";", "=>", "]", "else", "}" };
const decided = [_][]const u8{
    "!=",
    "<",
    "<=",
    "==",
    ">",
    ">=",
    "and",
    "catch",
    "or",
    "orelse",
    "{",
};

const widening = [_][]const u8{ "<<", "<<|", ">>", "^", "|" };
const openers = [_][]const u8{ "(", ",", "..", ":", ";", "=", "=>", "[", "return", "{" };
const region_scan_max: u32 = 256;

pub fn around(text: *const Text, options: struct { first: u32, last: u32 }) ?Region {
    assert(options.first <= options.last);
    assert(options.last < text.tokens.len);

    const left = left_side(text, options.first) orelse return null;
    const right = right_side(text, options.last) orelse return null;

    assert(left.index <= options.first);
    assert(right.index >= options.last);

    const offset = text.tokens[left.index].offset;
    const tail: Tail = .{ .first = options.last, .last = right.index };

    return .{
        .masked = left.masked or right.masked,
        .reduced = left.reduced or right.reduced,
        .shift = if (left.index == options.first) shift_after(text, &tail) else null,
        .span = .{ .length = text.tokens[right.index].end() - offset, .offset = offset },
    };
}

fn left_side(text: *const Text, first: u32) ?Side {
    assert(first < text.tokens.len);
    assert(text.source.len <= std.math.maxInt(u32));

    var side: Side = .{ .index = first, .masked = false, .reduced = false };
    var cursor = first;

    for (0..region_scan_max) |_| {
        if (cursor == 0) return side;

        cursor -= 1;

        const word = text.at(cursor);
        if (scan.word_in(&openers, word)) return side;
        if (ends_the_value(word)) return null;
        if (std.mem.eql(u8, word, "%")) side.reduced = true;
        if (std.mem.eql(u8, word, "&")) side.masked = side.masked or binary_at(text, cursor);

        if (scan.word_in(&.{ ")", "]" }, word)) {
            cursor = group_start(text, cursor) orelse return null;
        }

        side.index = cursor;
    }

    return null;
}

fn right_side(text: *const Text, last: u32) ?Side {
    assert(last < text.tokens.len);
    assert(text.source.len <= std.math.maxInt(u32));

    var side: Side = .{ .index = last, .masked = false, .reduced = false };
    var cursor = last;

    for (0..region_scan_max) |_| {
        cursor += 1;
        if (cursor >= text.tokens.len) return side;

        const word = text.at(cursor);
        if (scan.word_in(&closers, word)) return side;
        if (ends_the_value(word)) return null;
        if (std.mem.eql(u8, word, "%")) side.reduced = true;
        if (std.mem.eql(u8, word, "&")) side.masked = side.masked or binary_at(text, cursor);

        if (scan.word_in(&.{ "(", "[" }, word)) {
            cursor = group_end(text, cursor) orelse return null;
        }

        side.index = cursor;
    }

    return null;
}

fn ends_the_value(word: []const u8) bool {
    assert(word.len > 0);
    assert(word.len <= std.math.maxInt(u32));

    if (scan.word_in(&decided, word)) return true;
    if (word.len < 2) return false;
    if (word[word.len - 1] != '=') return false;
    return !std.ascii.isAlphanumeric(word[0]);
}

fn binary_at(text: *const Text, index: u32) bool {
    assert(index < text.tokens.len);
    assert(text.at(index).len > 0);

    if (index == 0) return false;

    const token = text.tokens[index - 1];
    if (token.kind == .identifier) return true;
    if (token.kind == .number) return true;
    return scan.word_in(&.{ ")", "]", ".*", ".?" }, text.at(index - 1));
}

fn shift_after(text: *const Text, tail: *const Tail) ?Tail {
    assert(tail.first <= tail.last);
    assert(tail.last < text.tokens.len);

    if (tail.last < tail.first + 2) return null;
    if (!std.mem.eql(u8, text.at(tail.first + 1), ">>")) return null;

    for (tail.first + 2..tail.last + 1) |index| {
        if (scan.word_in(&widening, text.at(@intCast(index)))) return null;
    }

    return .{ .first = tail.first + 2, .last = tail.last };
}

fn group_end(text: *const Text, open: u32) ?u32 {
    assert(open < text.tokens.len);
    assert(scan.word_in(&.{ "(", "[" }, text.at(open)));

    var depth: u32 = 0;
    const end = @min(text.tokens.len, @as(usize, open) + region_scan_max);

    for (open..end) |position| {
        const index: u32 = @intCast(position);
        const word = text.at(index);

        if (scan.word_in(&.{ "(", "[", "{" }, word)) depth += 1;

        if (scan.word_in(&.{ ")", "]", "}" }, word)) {
            depth -= 1;
            if (depth == 0) return index;
        }
    }

    return null;
}

fn group_start(text: *const Text, close: u32) ?u32 {
    assert(close < text.tokens.len);
    assert(scan.word_in(&.{ ")", "]" }, text.at(close)));

    var cursor = close;
    var depth: u32 = 0;

    for (0..region_scan_max) |_| {
        const word = text.at(cursor);

        if (scan.word_in(&.{ ")", "]", "}" }, word)) depth += 1;

        if (scan.word_in(&.{ "(", "[", "{" }, word)) {
            depth -= 1;
            if (depth == 0) return cursor;
        }

        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}
