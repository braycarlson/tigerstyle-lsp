const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming_support = @import("support.zig");
const scan = scylla.scan;
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const RecentType = @import("../recent.zig").RecentType;
const Token = scylla.Token;
const word_in = scan.word_in;

receivers: RecentType(u32, bool),
rows: RecentType(u32, Row),

const ZigMutations = @This();
const Mutation = struct { end: u32, offset: u32 };

const Row = struct {
    after: u32,
    pending: ?Mutation,
    references: Bindings.BindingReferences,
};

const deref_word = ".*";
const member_depth_max: u32 = 16;
const pointer_paren_qualifiers = [_][]const u8{ "addrspace", "align" };
const pointer_qualifiers = [_][]const u8{ "allowzero", "volatile" };
const target_count_max: u32 = 8;
const unwrap_word = "?";
pub const empty: ZigMutations = .{ .receivers = .empty, .rows = .empty };

pub fn within(
    mutations: *ZigMutations,
    context: *const Context,
    binding: u32,
    options: struct { after: u32, before: u32 },
) bool {
    assert(context.front.language == .zig);
    assert(binding < context.front.bindings().count());

    if (options.before <= options.after) return false;

    const held = mutations.rows.find(binding);
    const row = held orelse mutations.rows.insert(binding, mutations.row_start(context, binding));

    if (options.after < row.after) row.* = mutations.row_start(context, binding);

    row.after = options.after;

    for (0..context.front.bindings().reference_count()) |_| {
        const mutation = row.pending orelse return false;
        if (mutation.offset >= options.after) return mutation.end <= options.before;

        row.pending = mutations.mutation_next(context, &row.references);
    }

    return false;
}

fn row_start(mutations: *ZigMutations, context: *const Context, binding: u32) Row {
    assert(context.front.language == .zig);
    assert(binding < context.front.bindings().count());

    var references = context.front.bindings().references_of(binding);
    const pending = mutations.mutation_next(context, &references);

    return .{ .after = 0, .pending = pending, .references = references };
}

fn mutation_next(
    mutations: *ZigMutations,
    context: *const Context,
    references: *Bindings.BindingReferences,
) ?Mutation {
    assert(context.front.language == .zig);
    assert(context.source.len <= std.math.maxInt(u32));

    for (0..context.front.bindings().reference_count()) |_| {
        const reference = references.next() orelse return null;
        const offset = reference.name.offset;
        const end = mutations.mutation_end(context, offset) orelse continue;

        return .{
            .end = mutations.end_first(context, references.*, end),
            .offset = offset,
        };
    }

    return null;
}

fn end_first(
    mutations: *ZigMutations,
    context: *const Context,
    references: Bindings.BindingReferences,
    end: u32,
) u32 {
    assert(end > 0);
    assert(end <= context.source.len);

    var first = end;
    var nested = references;

    for (0..context.front.bindings().reference_count()) |_| {
        const reference = nested.next() orelse break;
        if (reference.name.offset >= first) break;

        const held = mutations.mutation_end(context, reference.name.offset) orelse continue;

        first = @min(first, held);
    }

    assert(first <= end);

    return first;
}

fn mutation_end(mutations: *ZigMutations, context: *const Context, offset: u32) ?u32 {
    const tokens = context.tokens;

    assert(offset < context.source.len);

    const index = context.lexer_index_at(offset) orelse return null;
    if (tokens[index].kind != .identifier) return null;
    if (takes_address_of(context, index)) return tokens[index].end();
    if (mutations.calls_mutating_method_end(context, index)) |end| return end;

    assert(index < tokens.len);

    return assigns_member_end(context, index);
}

fn assigns_member_end(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (is_zig_member(context, index)) return null;
    if (!naming_support.opens_a_statement(context, index)) return null;

    var cursor = index + 1;
    var saw_member = false;

    for (0..target_count_max) |_| {
        if (cursor >= tokens.len) return null;

        const token = tokens[cursor];

        if (token.is_punctuation(.dot)) {
            if (token.length != 1) break;
            if (cursor + 1 >= tokens.len) return null;
            if (tokens[cursor + 1].kind != .identifier) return null;

            cursor += 2;
            saw_member = true;

            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            const close = context.pairs.partner_of(cursor) orelse return null;
            if (close >= tokens.len) return null;

            cursor = close + 1;
            saw_member = true;

            continue;
        }

        break;
    }

    if (!saw_member) return null;
    if (cursor >= tokens.len) return null;
    if (!naming_support.assigns(context.text(tokens[cursor]))) return null;

    const end = tokens[cursor].end();

    assert(end > tokens[index].offset);

    return end;
}

fn calls_mutating_method_end(
    mutations: *ZigMutations,
    context: *const Context,
    index: u32,
) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (is_zig_member(context, index)) return null;

    const method = method_reached_from(context, index) orelse return null;
    const open = context.significant_after(method) orelse return null;

    assert(tokens[open].is_punctuation(.paren_open));

    if (mutations.takes_const_receiver(context, context.text(tokens[method]))) return null;

    const close = context.pairs.partner_of(open) orelse return tokens[open].end();
    const end = tokens[close].end();

    assert(end > tokens[index].offset);

    return end;
}

fn closes_zig_condition(context: *const Context, close: u32) bool {
    const tokens = context.tokens;

    assert(close < tokens.len);
    assert(tokens[close].is_punctuation(.paren_close));

    const open = context.pairs.open_of(close) orelse return false;
    const head = context.significant_before(open) orelse return false;

    return switch (tokens[head].kind) {
        .keyword => |keyword| switch (keyword) {
            .branch, .loop, .loop_unbounded, .match => true,
            else => false,
        },
        else => false,
    };
}

fn ends_zig_value(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    const token = tokens[index];

    switch (token.kind) {
        .identifier, .number, .string => return true,
        .punctuation => |punctuation| switch (punctuation) {
            .bracket_close => return true,
            .paren_close => return !closes_zig_condition(context, index),
            .dot => return std.mem.eql(u8, context.text(token), deref_word),
            .other => {
                if (!std.mem.eql(u8, context.text(token), unwrap_word)) return false;
                if (index == 0) return false;
                if (!tokens[index - 1].is_punctuation(.dot)) return false;
                return tokens[index - 1].length == 1;
            },
            else => return false,
        },
        .block_end, .block_start, .comment, .keyword, .newline => return false,
    }
}

fn is_zig_member(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const previous = context.significant_before(index) orelse return false;
    if (!context.tokens[previous].is_punctuation(.dot)) return false;
    return context.tokens[previous].length == 1;
}

fn method_reached_from(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    var cursor = index;
    var method: ?u32 = null;

    for (0..member_depth_max) |_| {
        const next = context.significant_after(cursor) orelse return null;

        if (tokens[next].is_punctuation(.paren_open)) return method;

        if (tokens[next].is_punctuation(.bracket_open)) {
            cursor = context.pairs.partner_of(next) orelse return null;
            method = null;

            continue;
        }

        if (!tokens[next].is_punctuation(.dot)) return null;
        if (tokens[next].length != 1) return null;

        const member = context.significant_after(next) orelse return null;

        if (tokens[member].kind == .identifier) {
            method = member;
        } else {
            if (!std.mem.eql(u8, context.text(tokens[member]), unwrap_word)) return null;

            method = null;
        }

        cursor = member;
    }

    return null;
}

fn parameter_is_mutable_pointer(context: *const Context, span: scylla.Span) bool {
    assert(span.end() <= context.source.len);
    assert(context.front.language == .zig);

    const tokens = context.tokens;
    const start = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());
    var cursor = start;

    for (0..end - start) |_| {
        if (cursor >= end) return false;
        if (Token.is_significant(tokens[cursor].kind)) break;

        cursor += 1;
    }

    if (cursor >= end) return false;
    if (!tokens[cursor].is_punctuation(.star)) return false;

    cursor += 1;

    for (0..end - start) |_| {
        if (cursor >= end) return true;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        if (token.is_keyword(.constant)) return false;

        const text = context.text(token);

        if (word_in(&pointer_qualifiers, text)) {
            cursor += 1;

            continue;
        }

        if (word_in(&pointer_paren_qualifiers, text)) {
            const open = context.significant_after(cursor) orelse return true;
            if (open >= end) return true;
            if (!tokens[open].is_punctuation(.paren_open)) return true;

            const close = context.pairs.partner_of(open) orelse return true;

            cursor = close + 1;

            continue;
        }

        return true;
    }

    return true;
}

fn takes_address_of(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    const amp = context.significant_before(index) orelse return false;
    if (!tokens[amp].is_punctuation(.ampersand)) return false;
    if (tokens[amp].length != 1) return false;

    const before = context.significant_before(amp) orelse return true;
    return !ends_zig_value(context, before);
}

fn takes_const_receiver(
    mutations: *ZigMutations,
    context: *const Context,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(context.front.language == .zig);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_named(name);
    var first: ?u32 = null;
    var matched: u32 = 0;

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse break;
        const held = bindings.at(index);
        if (held.class != .function) continue;
        if (!std.mem.eql(u8, context.span_text(held.name), name)) continue;

        if (first == null) {
            if (mutations.receivers.find(index)) |answer| return answer.*;

            first = index;
        }

        if (!binding_takes_const_receiver(context, held.node)) {
            matched = 0;

            break;
        }

        matched += 1;
    }

    const key = first orelse return false;

    return mutations.receivers.insert(key, matched > 0).*;
}

fn binding_takes_const_receiver(context: *const Context, node: u32) bool {
    assert(context.front.language == .zig);

    if (node >= context.front.node_count()) return false;

    const held = context.view(node).declaring_of().as_function() orelse return false;
    var parameters = held.parameters();
    const first = parameters.next() orelse return false;
    const type_span = first.type_span orelse return false;

    assert(type_span.end() <= context.source.len);

    return !parameter_is_mutable_pointer(context, type_span);
}
