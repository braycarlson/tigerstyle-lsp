const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const safety = @import("safety.zig");
const scan = scylla.scan;
const support = @import("support.zig");
const Context = @import("context.zig");
const Enclosures = @import("enclosures.zig");
const Frame = @import("frame.zig");
const Span = scylla.Span;
const Token = scylla.Token;
pub const explicit_sized_types = @import("types/explicit_sized_types.zig");
pub const large_value_parameter = @import("types/large_value_parameter.zig");
pub const pointer_depth = @import("types/pointer_depth.zig");
pub const restrict_pointers = @import("types/restrict_pointers.zig");
pub const simple_return_type = @import("types/simple_return_type.zig");
const element_depth_max: u32 = 16;
pub const function_type_scan_max: u32 = 256;
pub const pointer_qualifier_groups = [_][]const u8{ "addrspace", "align" };
pub const pointer_qualifier_words = [_][]const u8{ "allowzero", "const", "mut", "volatile" };
pub const pointer_qualifiers_max: u32 = 8;

fn code_marks_a_boundary(context: *const Context, tokens: []const Token, offset: u32) bool {
    const conventions = context.conventions;

    assert(conventions.pointer_boundary_markers.len > 0);
    assert(tokens.len <= context.tokens.len);
    assert(offset <= context.source.len);

    for (tokens, 0..) |token, position| {
        if (token.kind == .comment) continue;

        const text = context.text(token);

        if (token.kind != .string) {
            if (!scan.word_listed(conventions.pointer_boundary_markers, text)) continue;
            if (!marks_another_element(context, token, offset)) return true;

            continue;
        }

        if (position == 0) continue;

        const before = tokens[position - 1];
        const declares = before.is_keyword(.function) or before.is_keyword(.lambda);
        if (!declares) continue;

        const convention = safety.unquoted(text);

        if (!scan.word_listed(conventions.pointer_boundary_conventions, convention)) continue;
        if (!marks_another_element(context, token, offset)) return true;
    }

    return false;
}

fn marks_another_element(context: *const Context, marker: Token, offset: u32) bool {
    assert(marker.end() <= context.source.len);
    assert(offset <= context.source.len);

    var cursor = context.lexer_index_at(marker.offset) orelse return false;

    for (0..element_depth_max) |_| {
        const opener = enclosing_group_opener(context, cursor) orelse return false;
        if (!context.tokens[opener].opens_a_group()) return false;

        if (context.tokens[opener].is_punctuation(.paren_open)) {
            const closer = context.pairs.partner_of(opener) orelse return false;

            const element = element_around(context, .{
                .closer = closer,
                .cursor = cursor,
                .opener = opener,
            });

            if (!element.contains(offset)) return true;
        }

        cursor = opener;
    }

    return false;
}

fn element_around(
    context: *const Context,
    options: struct { closer: u32, cursor: u32, opener: u32 },
) Span {
    assert(options.opener < options.cursor);
    assert(options.cursor < options.closer);

    var start = options.opener;
    var position = options.opener + 1;

    for (options.opener..options.closer) |_| {
        if (position >= options.closer) break;

        const token = context.tokens[position];

        if (token.opens_a_group_or_block()) {
            position = context.pairs.partner_of(position) orelse options.closer;
        } else if (token.is_punctuation(.comma)) {
            if (position > options.cursor) break;

            start = position;
        } else {
            assert(position < options.closer);
        }

        position += 1;
    }

    const stop = @min(position, options.closer);

    return .between(.{
        .start = context.tokens[start].offset,
        .stop = context.tokens[stop].offset,
    });
}

pub fn identifier_length(text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));

    const end = for (text, 0..) |byte, offset| {
        if (!scan.is_identifier_part(byte)) break offset;
    } else text.len;

    assert(end <= text.len);

    return @intCast(end);
}

fn pointer_qualifier_length(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return null;
    if (text[0] == '?') return 1;
    if (text[0] == '\'') {
        const label = identifier_length(text[1..]);

        assert(label < text.len);

        return label + 1;
    }

    for (pointer_qualifier_words) |word| {
        if (!names_exactly(&.{ .name = word, .text = text })) continue;

        assert(word.len <= text.len);

        return @intCast(word.len);
    }

    for (pointer_qualifier_groups) |word| {
        if (!names_exactly(&.{ .name = word, .text = text })) continue;

        const group = std.mem.trimStart(u8, text[word.len..], scan.ascii_whitespace);
        if (group.len == 0) return null;
        if (group[0] != '(') return null;

        const length = group_length(group) orelse return null;

        assert(length <= group.len);

        return @intCast(text.len - group.len + length);
    }

    return null;
}

fn prototype_marks_a_boundary(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);
    assert(context.conventions.pointer_boundary_markers.len > 0);

    if (context.front.language != .zig) return false;

    const slot = Enclosures.slot_of(.parameters).?;
    var outward = context.enclosures.outward(context.front, .{ .offset = offset, .slot = slot });

    for (0..outward.positions.len + 1) |_| {
        const prototype = context.view(outward.next() orelse break);
        const span = prototype.span();

        assert(prototype.category() == .parameters);
        assert(span.end() <= context.source.len);

        if (!span.contains(offset)) continue;
        if (code_marks_a_boundary(context, context.tokens_in(span), offset)) return true;
    }

    return false;
}

pub fn declares_without_a_body(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    const bodies = context.conventions.pointer_boundary_bodies;
    if (bodies.len == 0) return false;

    const function = support.signature_owner(context, offset) orelse return false;
    const held = function.as_function() orelse return false;

    assert(function.signature_covers(offset));

    if (held.body() != null) return false;

    const tokens = context.tokens_in(function.span());
    if (tokens.len == 0) return false;
    return scan.word_listed(bodies, context.text(tokens[tokens.len - 1]));
}

pub fn enclosing_group_opener(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const ceiling: u32 = @min(index, @as(u32, @intCast(context.tokens.len)));
    const step_count: u32 = @min(ceiling, function_type_scan_max);
    var depth: u32 = 0;

    assert(ceiling <= context.tokens.len);
    assert(step_count <= function_type_scan_max);

    for (0..step_count) |step| {
        const cursor = ceiling - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (!token.opens_a_group_or_block()) continue;

        if (depth > 0) {
            depth -= 1;

            continue;
        }

        assert(cursor < index);

        return cursor;
    }

    return null;
}

pub fn group_length(text: []const u8) ?u32 {
    assert(text.len > 0);
    assert(text[0] == '(' or text[0] == '[');

    const open = text[0];
    const close: u8 = if (open == '(') ')' else ']';
    var depth: u32 = 0;

    for (text, 0..) |byte, offset| {
        if (byte == open) depth += 1;
        if (byte != close) continue;

        assert(depth > 0);

        depth -= 1;

        if (depth > 0) continue;

        assert(offset < text.len);

        return @intCast(offset + 1);
    }

    return null;
}

pub fn line_marks_a_boundary(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (context.conventions.pointer_boundary_markers.len == 0) return false;

    const line = context.line_span(context.line_of(offset));

    assert(line.end() <= context.source.len);

    return code_marks_a_boundary(context, context.tokens_in(line), offset);
}

pub fn names_exactly(options: *const struct { name: []const u8, text: []const u8 }) bool {
    assert(options.name.len > 0);
    if (!std.mem.startsWith(u8, options.text, options.name)) return false;
    if (options.text.len == options.name.len) return true;

    assert(options.text.len > options.name.len);

    return !scan.is_identifier_part(options.text[options.name.len]);
}

pub fn nests_a_boundary(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    if (context.conventions.pointer_boundary_markers.len == 0) return false;

    const offset = context.tokens[token].offset;
    var frames = Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;
        const opening = covering.frame.opening_token(context);
        const line = context.line_span(context.line_of(context.tokens[opening].offset));

        assert(covering.frame.covers(token));
        assert(line.end() <= context.source.len);

        if (code_marks_a_boundary(context, context.tokens_in(line), offset)) return true;
    }

    return false;
}

pub fn pointer_qualifiers_skipped(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = std.mem.trimStart(u8, text, scan.ascii_whitespace);

    for (0..pointer_qualifiers_max) |_| {
        const length = pointer_qualifier_length(rest) orelse break;

        assert(length > 0);
        assert(length <= rest.len);

        rest = std.mem.trimStart(u8, rest[length..], scan.ascii_whitespace);
    }

    assert(rest.len <= text.len);

    return rest;
}

pub fn signature_marks_a_boundary(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (context.conventions.pointer_boundary_markers.len == 0) return false;

    const owner = support.signature_owner(context, offset) orelse {
        return prototype_marks_a_boundary(context, offset);
    };

    const span = owner.span();
    const body = if (owner.as_function()) |held| held.body() else null;
    const end = if (body) |found| found.span().offset else span.end();

    assert(span.offset <= end);
    assert(end <= context.source.len);

    return code_marks_a_boundary(
        context,
        context.tokens_in(.between(.{ .start = span.offset, .stop = end })),
        offset,
    );
}

pub fn starts_a_type(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;

    assert(offset <= context.source.len);

    return context.view_at(.type, offset) != null;
}
