const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("../context.zig");
const Token = scylla.Token;
const View = scylla.View;

pub const Captured = struct {
    pointer: bool,
    sliced: bool = false,
    step: Step,
    subject: []const Token,
};

pub const Step = union(enum) {
    element,
    member: []const u8,
    unwrap,
    whole,
};

const Payload = struct {
    ordinal: u32,
    pointer: bool,
};

const Site = struct {
    node: View,
    offset: u32,
};

const arm_scan_max: u32 = 256;
const arrow = "=>";
const capture_bar = "|";
const else_word = "else";
const inline_word = "inline";
const loop_word = "for";
const optional_words = [_][]const u8{ "if", "while" };
const pointer_star = "*";
const range_dots = "..";

pub fn captured_by(context: *const Context, name: Token) ?Captured {
    assert(name.end() <= context.source.len);

    if (context.front.language != .zig) return null;

    const site = bound_site(context, name) orelse written_site(context, name) orelse return null;
    const node = site.node;
    const position = context.lexer_index_from(site.offset);
    const payload = payload_of(context, position) orelse return null;

    if (node.category() == .branch) {
        if (node.zig.kind() == .switch_case) return arm_captured(context, node, position, payload);
    }

    return header_captured(context, node, payload);
}

fn bound_site(context: *const Context, name: Token) ?Site {
    assert(name.end() <= context.source.len);
    assert(context.front.language == .zig);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name.span()) orelse return null;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return null,
    };
    if (bound >= bindings.count()) return null;

    const binding = bindings.at(bound);
    if (binding.node >= context.front.node_count()) return null;

    return .{ .node = context.view(binding.node), .offset = binding.name.offset };
}

fn written_site(context: *const Context, name: Token) ?Site {
    assert(name.end() <= context.source.len);
    assert(context.front.language == .zig);

    if (context.front.bindings().count() > 0) return null;

    const text = context.text(name);
    var current = context.front.view_at(.name, name.offset);

    for (0..scylla.limits.parse_depth_max) |_| {
        const node = current orelse return null;
        if (node.category() == .function) return null;

        const opens = node.category() == .branch or node.category() == .loop;

        if (opens) {
            if (written_between_bars(context, node, text, name.offset)) |offset| {
                return .{ .node = node, .offset = offset };
            }
        }

        current = node.parent();
    }

    return null;
}

fn written_between_bars(
    context: *const Context,
    node: View,
    name: []const u8,
    until: u32,
) ?u32 {
    assert(name.len > 0);
    assert(until <= context.source.len);
    assert(node.span().offset <= until);

    const tokens = context.code_tokens;
    const first = scylla.stream.index_from(Token, tokens, node.span().offset);
    const last = scylla.stream.index_from(Token, tokens, until);

    assert(first <= last);

    var inside = false;

    for (tokens[first..last][0..@min(last - first, arm_scan_max)], first..) |token, index| {
        const text = context.text(token);

        if (std.mem.eql(u8, text, capture_bar)) {
            if (inside) {
                inside = false;
            } else if (index > first) {
                const before = context.text(tokens[index - 1]);

                inside = std.mem.eql(u8, before, ")") or std.mem.eql(u8, before, arrow);
            } else {
                return null;
            }

            continue;
        }

        if (!inside) continue;
        if (std.mem.eql(u8, text, name)) return token.offset;
    }

    return null;
}

fn payload_of(context: *const Context, position: u32) ?Payload {
    assert(position < context.tokens.len);

    var ordinal: u32 = 0;
    var cursor = position;

    for (0..position) |_| {
        cursor -= 1;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (std.mem.eql(u8, text, capture_bar)) {
            const before = context.text(context.tokens[position - 1]);
            const starred = std.mem.eql(u8, before, pointer_star);

            return .{ .ordinal = ordinal, .pointer = starred };
        }

        if (token.is_punctuation(.comma)) {
            ordinal += 1;

            continue;
        }

        if (std.mem.eql(u8, text, pointer_star)) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind != .identifier) return null;
    }

    return null;
}

fn header_captured(context: *const Context, node: View, payload: Payload) ?Captured {
    assert(node.span().end() <= context.source.len);
    assert(payload.ordinal < context.tokens.len);

    const tokens = context.tokens_in(node.span());
    const open = for (tokens, 0..) |token, index| {
        if (token.is_punctuation(.paren_open)) break index;
    } else return null;
    if (open == 0) return null;

    const start = context.lexer_index_from(node.span().offset);
    const close = context.pairs.partner_of(@intCast(start + open)) orelse return null;
    const header = context.tokens[start + open + 1 .. close];
    const word = context.text(tokens[open - 1]);

    for (optional_words) |optional| {
        if (!std.mem.eql(u8, word, optional)) continue;

        const bar = next_significant(context, close + 1) orelse return null;
        if (!std.mem.eql(u8, context.text(context.tokens[bar]), capture_bar)) return null;

        return .{ .pointer = payload.pointer, .step = .unwrap, .subject = header };
    }

    if (!std.mem.eql(u8, word, loop_word)) return null;

    const subject = comma_item(header, payload.ordinal) orelse return null;
    const range = range_of(context, subject);
    if (range == .counted) return null;

    return .{
        .pointer = payload.pointer,
        .sliced = range == .sliced,
        .step = .element,
        .subject = subject,
    };
}

fn range_of(context: *const Context, subject: []const Token) enum { counted, none, sliced } {
    assert(subject.len <= context.tokens.len);
    assert(context.front.language == .zig);

    var depth: u32 = 0;
    var ranged = false;

    for (subject) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (!std.mem.eql(u8, context.text(token), range_dots)) continue;
        if (depth == 0) return .counted;

        ranged = true;
    }

    return if (ranged) .sliced else .none;
}

fn comma_item(tokens: []const Token, ordinal: u32) ?[]const Token {
    assert(ordinal < std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var position: u32 = 0;
    var start: usize = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!token.is_punctuation(.comma)) continue;
        if (position == ordinal) return tokens[start..index];

        position += 1;
        start = index + 1;
    }

    assert(start <= tokens.len);

    if (position != ordinal) return null;

    return if (start < tokens.len) tokens[start..] else null;
}

fn arm_captured(
    context: *const Context,
    arm: View,
    position: u32,
    payload: Payload,
) ?Captured {
    assert(arm.span().end() <= context.source.len);
    assert(position < context.tokens.len);

    if (payload.ordinal > 0) return null;

    const match = arm.parent() orelse return null;
    if (match.category() != .match) return null;

    const start = context.lexer_index_from(match.span().offset);
    const open = for (start..context.tokens.len) |index| {
        if (context.tokens[index].is_punctuation(.paren_open)) break index;
    } else return null;
    const close = context.pairs.partner_of(@intCast(open)) orelse return null;
    const step = arm_step(context, context.tokens[position].offset) orelse return null;

    return .{
        .pointer = payload.pointer,
        .step = step,
        .subject = context.tokens[open + 1 .. close],
    };
}

fn arm_step(context: *const Context, offset: u32) ?Step {
    assert(offset < context.source.len);

    const tokens = context.code_tokens;
    const position = scylla.stream.index_from(Token, tokens, offset);
    const scan_count = @min(position, arm_scan_max);
    const arrow_index = for (0..scan_count) |step| {
        const index = position - 1 - step;
        if (std.mem.eql(u8, context.text(tokens[index]), arrow)) break index;
    } else return null;
    if (arrow_index == 0) return null;

    if (std.mem.eql(u8, context.text(tokens[arrow_index - 1]), else_word)) {
        if (arrow_index < 2) return null;
        if (std.mem.eql(u8, context.text(tokens[arrow_index - 2]), inline_word)) return null;
        return .whole;
    }

    if (!tag_ending(tokens, arrow_index)) return null;

    var first = arrow_index - 2;

    for (0..scan_count) |_| {
        if (first == 0) return null;
        if (!tokens[first - 1].is_punctuation(.comma)) break;
        if (!tag_ending(tokens, first - 1)) break;

        first -= 3;
    }

    if (first == 0) return null;
    if (std.mem.eql(u8, context.text(tokens[first - 1]), inline_word)) return null;
    return .{ .member = context.text(tokens[arrow_index - 1]) };
}

fn tag_ending(tokens: []const Token, end: usize) bool {
    assert(end < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (end < 2) return false;
    if (tokens[end - 1].kind != .identifier) return false;
    return tokens[end - 2].is_punctuation(.dot);
}

fn next_significant(context: *const Context, start: usize) ?usize {
    assert(start <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens[start..], start..) |token, position| {
        if (Token.is_significant(token.kind)) return position;
    }

    return null;
}
