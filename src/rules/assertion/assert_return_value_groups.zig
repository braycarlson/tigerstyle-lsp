const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value_checks = @import("assert_return_value_checks.zig");
const owners = @import("../owners.zig");
const Context = @import("../context.zig");
const RustView = scylla.rust.View;
const Token = scylla.Token;
const significant_previous = assert_return_value_checks.significant_previous;
const stream = scylla.stream;

const Group = struct {
    close: u32,
    open: u32,
    opener: usize,
};

pub const OpaqueGroups = struct {
    until: u32 = 0,

    pub fn step(
        groups: *OpaqueGroups,
        context: *const Context,
        value: []const Token,
        index: usize,
    ) bool {
        assert(index < value.len);
        assert(value.len <= context.tokens.len);

        const token = value[index];
        if (token.offset < groups.until) return true;
        if (!token.opens_a_group_or_block()) return false;

        const open = context.lexer_index_at(token.offset) orelse return false;
        const close = context.pairs.partner_of(open) orelse return false;

        assert(close > open);

        if (!holds_no_operand(context, value, &.{
            .close = close,
            .open = open,
            .opener = index,
        })) return false;

        groups.until = context.tokens[close].end();

        return true;
    }
};

pub fn rust_literal_start(context: *const Context, value: []const Token, close: usize) ?usize {
    assert(close < value.len);
    assert(value.len <= context.tokens.len);

    if (context.front.language != .rust) return null;
    if (value[close].kind != .block_end) return null;

    const brace = context.lexer_index_at(value[close].offset) orelse return null;
    const literal = owners.innermost_at(context, RustView, brace) orelse return null;
    if (literal.kind() != .expr_struct) return null;

    const reader = literal.parent() orelse return null;

    switch (reader.kind()) {
        .expr_field, .expr_method_call => {},
        else => return null,
    }

    const start = stream.index_at(Token, value, literal.span().offset) orelse return null;

    assert(start < close);

    return start;
}

fn holds_no_operand(context: *const Context, value: []const Token, group: *const Group) bool {
    assert(group.open < group.close);
    assert(group.opener < value.len);

    if (is_read_through(context, value, group.close)) return true;
    if (context.front.language != .rust) return false;
    if (opens_macro_arguments(context, value, group.opener)) return true;
    if (context.tokens[group.open].kind != .block_start) return false;
    return opens_rust_fields(context, group.open);
}

fn is_read_through(context: *const Context, value: []const Token, close: u32) bool {
    assert(value.len > 0);
    assert(close < context.tokens.len);

    const after = context.significant_after(close) orelse return false;
    const token = context.tokens[after];

    if (token.offset >= value[value.len - 1].end()) return false;
    if (token.is_punctuation(.bracket_open)) return true;
    if (!token.is_punctuation(.dot)) return false;

    const member = context.significant_after(after) orelse return false;

    return switch (context.tokens[member].kind) {
        .identifier, .number => true,
        else => false,
    };
}

fn opens_macro_arguments(context: *const Context, value: []const Token, index: usize) bool {
    assert(context.front.language == .rust);
    assert(index < value.len);

    const sign = significant_previous(value, index) orelse return false;
    if (!std.mem.eql(u8, context.text(value[sign]), "!")) return false;

    const name = significant_previous(value, sign) orelse return false;

    return value[name].kind == .identifier;
}

fn opens_rust_fields(context: *const Context, open: u32) bool {
    assert(context.front.language == .rust);
    assert(context.tokens[open].kind == .block_start);

    const owner = owners.innermost_at(context, RustView, open) orelse return false;

    return owner.kind() == .expr_struct;
}
