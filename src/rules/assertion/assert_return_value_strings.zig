const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const assert_return_value_languages = @import("assert_return_value_languages.zig");
const Context = @import("../context.zig");
const PythonKind = scylla.python.Kind;
const Token = scylla.Token;
const scan = scylla.scan;

const Chain = struct {
    end: u32 = 0,
    has_string: bool = false,
};

pub const Operators = struct {
    chains: [level_count_max]Chain = @splat(.{}),
    f_string_depth: u32 = 0,
    level: u32 = 0,

    pub fn builds_a_string(
        operators: *Operators,
        context: *const Context,
        value: []const Token,
        index: usize,
    ) bool {
        assert(index < value.len);
        assert(value.len <= context.tokens.len);

        if (context.front.language != .python) return false;

        const text = context.text(value[index]);

        if (std.mem.eql(u8, text, "%")) {
            const start = percent_left_start(context, value, index);

            return term_is_string(value[start..index]);
        }

        if (!std.mem.eql(u8, text, "+")) return false;
        if (operators.level >= level_count_max) return chain_at(context, value, index).has_string;

        const chain = &operators.chains[operators.level];

        if (index >= chain.end) chain.* = chain_at(context, value, index);

        assert(index < chain.end);

        return chain.has_string;
    }

    pub fn step(operators: *Operators, token: Token) void {
        assert(token.length <= std.math.maxInt(u32) - token.offset);
        assert(operators.f_string_depth < std.math.maxInt(u32));
        assert(operators.level < std.math.maxInt(u32));

        operators.f_string_depth = f_string_step(operators.f_string_depth, token);

        if (operators.f_string_depth > 0) return;
        if (token.opens_a_group_or_block()) operators.level += 1;
        if (token.closes_a_group_or_block()) operators.level -|= 1;
    }
};

const level_count_max: u32 = 201;

pub fn spells_a_string(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return false;

    const inner = assert_return_value.unwrap_token_parens(value);
    if (inner.len == 0) return false;
    if (term_is_string(inner)) return true;

    var operators: Operators = .{};
    var formats_string = false;
    var concats_string = false;

    for (inner, 0..) |token, index| {
        operators.step(token);

        if (operators.f_string_depth > 0) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (operators.level > 0) continue;

        const text = context.text(token);

        if (std.mem.eql(u8, text, "%")) {
            if (term_is_string(inner[0..index])) formats_string = true;

            continue;
        }

        if (std.mem.eql(u8, text, "+")) {
            if (operators.builds_a_string(context, inner, index)) concats_string = true;

            continue;
        }

        if (token.is_keyword(.branch)) return false;
        if (token.is_keyword(.branch_else)) return false;

        if (token.kind == .punctuation) {
            if (assert_return_value.is_arithmetic(context, text)) return false;
        }

        if (token.is_punctuation(.comma)) return false;
    }

    return formats_string or concats_string;
}

fn term_is_string(tokens: []const Token) bool {
    assert(tokens.len <= std.math.maxInt(u32));

    const inner = assert_return_value.unwrap_token_parens(tokens);
    if (inner.len == 0) return false;

    var f_depth: u32 = 0;
    var has_string = false;

    for (inner) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const exact = token.exact_kind(PythonKind);

        if (f_depth == 0) {
            if (token.kind != .string) return false;

            has_string = true;

            if (exact == .f_string_start) f_depth += 1;

            continue;
        }

        if (exact == .f_string_start) {
            f_depth += 1;
        } else if (exact == .f_string_end) {
            f_depth -= 1;
        } else {}
    }

    assert(inner.len > 0);

    return has_string and f_depth == 0;
}

pub fn term_is_string_or_parameter(context: *const Context, tokens: []const Token) bool {
    assert(context.front.language == .python);
    assert(tokens.len <= context.tokens.len);

    if (term_is_string(tokens)) return true;

    const inner = assert_return_value.unwrap_token_parens(tokens);
    if (inner.len != 1) return false;
    if (inner[0].kind != .identifier) return false;

    return assert_return_value_languages.is_string_typed_parameter(
        context,
        inner[0].offset,
        context.text(inner[0]),
    );
}

fn chain_at(context: *const Context, value: []const Token, index: usize) Chain {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    const start = chain_start(context, value, index);
    const end = chain_end(context, value, index);

    assert(start <= index);
    assert(end > index);

    return .{ .end = @intCast(end), .has_string = chain_has_string(context, value[start..end]) };
}

fn chain_has_string(context: *const Context, chain: []const Token) bool {
    assert(chain.len > 0);
    assert(chain.len <= context.tokens.len);

    var depth: u32 = 0;
    var f_depth: u32 = 0;
    var term_start: usize = 0;

    for (chain, 0..) |token, position| {
        f_depth = f_string_step(f_depth, token);

        if (f_depth > 0) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!std.mem.eql(u8, context.text(token), "+")) continue;
        if (term_is_string_or_parameter(context, chain[term_start..position])) return true;

        term_start = position + 1;
    }

    return term_is_string_or_parameter(context, chain[term_start..]);
}

fn chain_start(context: *const Context, value: []const Token, index: usize) usize {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    var cursor = index;
    var depth: u32 = 0;
    var f_depth: u32 = 0;

    for (0..index) |_| {
        const token = value[cursor - 1];
        const f_depth_next = f_string_step_reverse(f_depth, token);

        if (@max(f_depth, f_depth_next) > 0) {
            f_depth = f_depth_next;
            cursor -= 1;

            continue;
        }

        if (token.closes_a_group_or_block()) depth += 1;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) {
                assert(cursor <= index);

                return cursor;
            }

            depth -= 1;
        }

        if (depth == 0) {
            if (!std.mem.eql(u8, context.text(token), "+")) {
                if (breaks_a_term(context, token)) {
                    assert(cursor <= index);

                    return cursor;
                }
            }
        }

        cursor -= 1;
    }

    return 0;
}

fn chain_end(context: *const Context, value: []const Token, index: usize) usize {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    var depth: u32 = 0;
    var f_depth: u32 = 0;

    for (value[index + 1 ..], index + 1..) |token, position| {
        const f_depth_next = f_string_step(f_depth, token);

        if (@max(f_depth, f_depth_next) > 0) {
            f_depth = f_depth_next;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            if (depth == 0) return position;

            depth -= 1;
        }

        if (depth == 0) {
            if (!std.mem.eql(u8, context.text(token), "+")) {
                if (breaks_a_term(context, token)) return position;
            }
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return value.len;
}

fn percent_left_start(context: *const Context, value: []const Token, index: usize) usize {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    var cursor = index;
    var depth: u32 = 0;
    var f_depth: u32 = 0;

    for (0..index) |_| {
        const token = value[cursor - 1];
        const f_depth_next = f_string_step_reverse(f_depth, token);

        if (@max(f_depth, f_depth_next) > 0) {
            f_depth = f_depth_next;
            cursor -= 1;

            continue;
        }

        if (token.closes_a_group_or_block()) depth += 1;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) {
                assert(cursor <= index);

                return cursor;
            }

            depth -= 1;
        }

        if (depth == 0) {
            if (breaks_a_term(context, token)) {
                assert(cursor <= index);

                return cursor;
            }
        }

        cursor -= 1;
    }

    return 0;
}

fn breaks_a_term(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (!Token.is_significant(token.kind)) return false;
    if (assert_return_value.separates_operands(context, token)) return true;

    const text = context.text(token);

    if (scan.word_in(&assert_return_value.comparisons, text)) return true;
    if (scan.word_in(&assert_return_value.angles, text)) return true;
    if (token.kind == .keyword) return true;
    if (token.kind != .punctuation) return false;
    if (assert_return_value.is_arithmetic(context, text)) return true;
    return scan.word_in(&assert_return_value.bitwise, text);
}

fn f_string_step(depth: u32, token: Token) u32 {
    assert(depth < std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const exact = token.exact_kind(PythonKind) orelse return depth;
    if (exact == .f_string_start) return depth + 1;
    if (exact == .f_string_end) return depth -| 1;
    return depth;
}

fn f_string_step_reverse(depth: u32, token: Token) u32 {
    assert(depth < std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const exact = token.exact_kind(PythonKind) orelse return depth;
    if (exact == .f_string_end) return depth + 1;
    if (exact == .f_string_start) return depth -| 1;
    return depth;
}
