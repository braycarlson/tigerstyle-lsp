const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_nested_functions = @import("no_nested_functions.zig");
const ArrayType = scylla.ArrayType;
const Chains = @import("../../linter.zig").Chains;
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const Front = scylla.Front;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;

chains: Chains,
entries: ArrayType(Entry),
front: ?*const Front,

const ReturnedNames = @This();

const Entry = struct {
    function: u32,
    name: Span,
    position: u32,
};

const Origin = struct {
    function: u32,
    limit: u32,
    position: u32,
};

pub const Returns = struct {
    candidates: Chains.Candidates,
    function: u32,
    name: []const u8,
    names: *const ReturnedNames,

    pub fn next(returns: *Returns) ?u32 {
        const source = returns.names.front.?.source;

        assert(returns.name.len > 0);

        for (0..returns.names.entries.count()) |_| {
            const entry = returns.names.entries.get(returns.candidates.next() orelse return null);
            if (entry.function != returns.function) continue;
            if (std.mem.eql(u8, entry.name.text(source), returns.name)) return entry.position;
        }

        return null;
    }
};

const parenthesized_depth_max: u32 = 16;
const return_depth_max: u32 = 4;

pub fn init(gpa: std.mem.Allocator, token_count_max: u32) std.mem.Allocator.Error!ReturnedNames {
    assert(token_count_max > 0);

    var chains: Chains = try .init(gpa, token_count_max);
    errdefer chains.deinit(gpa);

    return .{ .chains = chains, .entries = try .init(gpa, token_count_max), .front = null };
}

pub fn deinit(names: *ReturnedNames, gpa: std.mem.Allocator) void {
    assert(names.entries.capacity() == names.chains.links.len);

    names.entries.deinit(gpa);
    names.chains.deinit(gpa);
    names.* = undefined;
}

pub fn reset(names: *ReturnedNames) void {
    names.front = null;

    assert(names.entries.capacity() > 0);
}

pub fn ensure(names: *ReturnedNames, context: *const Context) void {
    assert(context.tokens.len <= names.entries.capacity());

    if (names.front) |held| {
        assert(held == context.front);

        return;
    }

    names.entries.clear();

    for (context.tokens, 0..) |token, offset| {
        if (!token.is_keyword(.@"return")) continue;

        const position: u32 = @intCast(offset);
        const function = context.function_at(token.offset) orelse continue;
        const frame = Frame.of(context, function) orelse continue;
        if (!frame.covers(position)) continue;

        const length: u32 = @intCast(context.tokens.len);

        names.returned_collect(context, &.{
            .function = function.index(),
            .limit = @min(frame.end orelse length, length),
            .position = position,
        });
    }

    names.chains_build(context);
}

fn chains_build(names: *ReturnedNames, context: *const Context) void {
    const count = names.entries.count();

    assert(names.front == null);
    assert(count <= names.chains.links.len);

    names.chains.clear(count);

    for (1..count + 1) |behind| {
        const index: u32 = @intCast(count - behind);
        const entry = names.entries.get(index);
        const name = context.span_text(entry.name);

        names.chains.link(.{
            .index = index,
            .slot = slot_of(context.front, entry.function, name),
        });
    }

    names.front = context.front;
}

pub fn returns_of(names: *const ReturnedNames, function: u32, name: []const u8) Returns {
    assert(function < names.front.?.node_count());
    assert(name.len > 0);

    return .{
        .candidates = names.chains.candidates(slot_of(names.front.?, function, name)),
        .function = function,
        .name = name,
        .names = names,
    };
}

fn slot_of(front: *const Front, function: u32, name: []const u8) u32 {
    assert(function < front.node_count());
    assert(name.len > 0);

    var hasher: std.hash.Fnv1a_32 = .init();

    hasher.update(name);
    hasher.update(std.mem.asBytes(&function));

    const slot = hasher.final() % Chains.head_count;

    assert(slot < Chains.head_count);

    return slot;
}

fn returned_collect(names: *ReturnedNames, context: *const Context, origin: *const Origin) void {
    assert(context.tokens[origin.position].is_keyword(.@"return"));
    assert(origin.position < origin.limit);

    if (context.view(origin.function) == .javascript) {
        const offset = context.tokens[origin.position].offset;

        if (context.front.view_at(.@"return", offset)) |held| {
            names.javascript_collect(context, origin, held);

            return;
        }
    }

    const start = origin.position + 1;
    const end = statement_end(context.tokens, .{ .end = origin.limit, .start = start });

    names.value_collect(context, origin, .{ .end = end, .start = start });
}

fn javascript_collect(
    names: *ReturnedNames,
    context: *const Context,
    origin: *const Origin,
    held: View,
) void {
    assert(held == .javascript);
    assert(held.category() == .@"return");

    const raw = held.child_first() orelse return;
    const value = javascript_value_of(raw);

    const holder = switch (value.javascript.kind()) {
        .identifier_node => {
            names.push(origin, value.span());

            return;
        },
        .array => value,
        .call_expression, .new_expression => View{
            .javascript = value.javascript.child_first_of(.arguments) orelse return,
        },
        else => return,
    };

    var children = holder.children();

    assert(context.source.len >= holder.span().end());

    for (0..children.remaining) |_| {
        const child = children.next() orelse return;
        const item = no_nested_functions.unwrap_callee_parens(child);

        if (item.javascript.kind() == .identifier_node) names.push(origin, item.span());
    }
}

fn javascript_value_of(raw: View) View {
    assert(raw == .javascript);
    assert(raw.index() < raw.node_count());

    var current = raw;

    for (0..parenthesized_depth_max) |_| {
        const inner = switch (current.javascript.kind()) {
            .as_expression,
            .await_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.child_first(),
            .sequence_expression => current.children().last(),
            else => return current,
        };

        current = inner orelse return current;
    }

    return current;
}

fn statement_end(tokens: []const Token, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var depth: u32 = 0;

    for (tokens[range.start..range.end], range.start..) |token, offset| {
        if (token.opens_a_group()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        switch (token.kind) {
            .block_end, .block_start, .newline => return @intCast(offset),
            .punctuation => |punctuation| if (punctuation == .semicolon) return @intCast(offset),
            else => {},
        }
    }

    return range.end;
}

fn value_collect(
    names: *ReturnedNames,
    context: *const Context,
    origin: *const Origin,
    value: TokenRange,
) void {
    assert(value.start <= value.end);
    assert(value.end <= context.tokens.len);

    var range = trimmed_range(context.tokens, value) orelse return;

    for (0..return_depth_max) |_| {
        names.items_collect(context, origin, range);

        const close = range.end - 1;
        if (!context.tokens[close].closes_a_group()) return;

        const partner = context.pairs.partner_of(close) orelse return;
        if (partner < range.start) return;

        const inner: TokenRange = .{ .end = close, .start = partner + 1 };

        if (partner == range.start) {
            if (!opens_a_sequence_group(context, partner)) return;

            range = trimmed_range(context.tokens, inner) orelse return;

            continue;
        }

        if (!context.tokens[close].is_punctuation(.paren_close)) return;

        assert(partner < close);

        names.items_collect(context, origin, inner);

        return;
    }
}

fn opens_a_sequence_group(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.offset < context.source.len);

    const byte = context.source[token.offset];

    return byte == '(' or byte == '[';
}

fn trimmed_range(tokens: []const Token, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var start = range.start;
    var end = range.end;

    for (0..range.end - range.start) |_| {
        if (start >= end) return null;
        if (!skips_edge_token(tokens[start])) break;

        start += 1;
    }

    for (0..end - start) |_| {
        if (start >= end) return null;
        if (!skips_edge_token(tokens[end - 1])) break;

        end -= 1;
    }

    if (start >= end) return null;

    assert(start < end);

    return .{ .end = end, .start = start };
}

fn skips_edge_token(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const skipped = switch (token.kind) {
        .block_end, .block_start, .comment, .newline => true,
        .punctuation => |punctuation| punctuation == .semicolon,
        .identifier, .keyword, .number, .string => false,
    };

    if (skipped) assert(token.kind != .identifier);

    return skipped;
}

fn items_collect(
    names: *ReturnedNames,
    context: *const Context,
    origin: *const Origin,
    range: TokenRange,
) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const items = context.tokens[range.start..range.end];
    var depth: u32 = 0;
    var start: usize = 0;

    for (0..items.len + 1) |offset| {
        if (offset < items.len) {
            const token = items[offset];

            if (token.opens_a_group_or_block()) depth += 1;
            if (token.closes_a_group_or_block()) depth -|= 1;
            if (depth > 0) continue;
            if (!token.is_punctuation(.comma)) continue;
        }

        if (sole_identifier_of(items[start..offset])) |name| names.push(origin, name.span());

        start = offset + 1;
    }
}

fn sole_identifier_of(item: []const Token) ?Token {
    assert(item.len <= std.math.maxInt(u32));

    var found: ?Token = null;

    for (item) |token| {
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (found != null) return null;

        found = token;
    }

    const token = found orelse return null;
    if (token.kind != .identifier) return null;

    assert(token.length > 0);

    return token;
}

fn push(names: *ReturnedNames, origin: *const Origin, name: Span) void {
    assert(name.length > 0);
    assert(!names.entries.full());

    names.entries.push(.{
        .function = origin.function,
        .name = name,
        .position = origin.position,
    });
}
