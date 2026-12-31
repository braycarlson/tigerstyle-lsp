const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_types = @import("../rust_types.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const TokenRange = Context.TokenRange;

pub const Query = struct {
    assertion: u32,
    macro: u32,
    range: TokenRange,
};

const fragment_marks = [_][]const u8{ "#", "$" };
const operand_token_count_max: u32 = 64;

const operators = [_][]const u8{
    "!=",
    "%",
    "&&",
    "*",
    "+",
    "-",
    ".",
    "..",
    "..=",
    "/",
    "::",
    "<",
    "<=",
    "==",
    ">",
    ">=",
    "?",
    "^",
    "||",
};

const token_count_max: u32 = 1024;

pub fn may_rebind(context: *const Context, query: *const Query) bool {
    assert(query.macro <= query.assertion);
    assert(query.assertion < query.range.start);

    if (!holds_a_name(context, query.range)) return false;
    if (query.macro == query.assertion) return !rust_types.reads_a_scope_at(context, query.macro);
    if (query.assertion - query.macro > token_count_max) return true;
    if (query.range.end - query.range.start > operand_token_count_max) return true;
    if (names_a_fragment(context, query.range)) return true;

    for (query.macro + 1..query.assertion) |position| {
        const index: u32 = @intCast(position);
        if (context.tokens[index].kind != .identifier) continue;
        if (stands_by_an_operator(context, index)) continue;
        if (reads(context, query.range, context.text(context.tokens[index]))) return true;
    }

    return false;
}

fn holds_a_name(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (context.tokens[range.start..range.end]) |token| {
        if (token.kind == .identifier) return true;
    }

    return false;
}

fn names_a_fragment(context: *const Context, range: TokenRange) bool {
    assert(range.start > 0);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |position| {
        if (context.tokens[position].kind != .identifier) continue;

        const before = context.text(context.tokens[position - 1]);
        if (scan.word_in(&fragment_marks, before)) return true;
    }

    return false;
}

fn reads(context: *const Context, range: TokenRange, name: []const u8) bool {
    assert(range.start < range.end);
    assert(name.len > 0);

    for (range.start..range.end) |position| {
        const token = context.tokens[position];
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), name)) return true;
    }

    return false;
}

fn stands_by_an_operator(context: *const Context, index: u32) bool {
    assert(index > 0);
    assert(index + 1 < context.tokens.len);

    if (scan.word_in(&operators, context.text(context.tokens[index - 1]))) return true;
    return scan.word_in(&operators, context.text(context.tokens[index + 1]));
}
