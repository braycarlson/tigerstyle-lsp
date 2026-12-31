const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("context.zig");
const line_deletions = @import("line_deletions.zig");
const Edit = line_deletions.Edit;
const Span = scylla.Span;

const Neighbours = struct {
    left: u8,
    right: u8,

    fn fuse(neighbours: Neighbours) bool {
        if (stands_alone(neighbours.left)) return false;
        if (stands_alone(neighbours.right)) return false;
        if (neighbours.right == '.') return dots_a_number(neighbours.left);
        return names(neighbours.left) == names(neighbours.right);
    }

    fn dots_a_number(byte: u8) bool {
        return byte == '.' or std.ascii.isDigit(byte);
    }

    fn names(byte: u8) bool {
        if (byte >= 0x80) return true;
        if (scan.is_identifier_part(byte)) return true;

        return switch (byte) {
            '"', '#', '$', '\'', '@', '\\', '`' => true,
            else => false,
        };
    }

    fn stands_alone(byte: u8) bool {
        if (scan.is_ascii_whitespace(byte)) return true;

        return switch (byte) {
            '(', ')', ',', ';', '[', ']', '{', '}' => true,
            else => false,
        };
    }
};

const inline_whitespace = " \t";
const line_break = "\n";
const script_separators = [_][]const u8{ "\u{2028}", "\u{2029}" };
const windows_line_break = "\r\n";

pub fn edit_of(context: *const Context, removed: Span) Edit {
    assert(removed.length > 0);
    assert(removed.end() <= context.source.len);

    const lines: line_deletions.Lines = .{
        .first = context.line_of(removed.offset),
        .last = context.line_of(removed.end() - 1),
    };

    const opening = context.line_span(lines.first);
    const closing = context.line_span(lines.last);
    const before = context.source[opening.offset..removed.offset];
    const after = context.source[removed.end()..closing.end()];
    const kept: u32 = @intCast(std.mem.trimEnd(u8, before, scan.ascii_whitespace).len);
    const code_end = opening.offset + kept;

    if (std.mem.trimStart(u8, after, scan.ascii_whitespace).len == 0) {
        if (kept == 0) return line_deletions.edit_of(context, lines);
        return .{ .span = .between(.{ .start = code_end, .stop = closing.end() }) };
    }

    const gap = after.len - std.mem.trimStart(u8, after, inline_whitespace).len;
    const next = removed.end() + @as(u32, @intCast(gap));

    if (kept > 0) {
        if (line_break_of(context, removed, next)) |replacement| {
            return .{
                .replacement = replacement,
                .span = .between(.{ .start = code_end, .stop = next }),
            };
        }
    }

    const neighbours: Neighbours = .{
        .left = left_of(context, .between(.{ .start = opening.offset, .stop = removed.offset })),
        .right = context.source[next],
    };

    return .{
        .replacement = if (neighbours.fuse()) " " else "",
        .span = .between(.{ .start = removed.offset, .stop = next }),
    };
}

pub fn line_break_in(context: *const Context, removed: Span) ?[]const u8 {
    assert(removed.length > 0);
    assert(removed.end() <= context.source.len);

    return switch (context.front.language) {
        .go, .odin => indented_break(context, removed),
        .javascript, .typescript => script_break(context, removed),
        .css, .markup, .python, .rust, .zig => null,
    };
}

fn begins_a_statement(context: *const Context, offset: u32) bool {
    assert(context.front.language == .odin);
    assert(offset < context.source.len);

    const node = context.node_from(offset);
    if (node == context.front.node_count()) return false;

    const held = context.view(node);
    if (held.span().offset != offset) return false;

    const parent = held.parent() orelse return false;

    return switch (parent.odin.kind()) {
        .block, .foreign_block, .source_file, .switch_case, .switch_statement => true,
        else => false,
    };
}

fn holds_a_script_break(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.findAny(u8, text, windows_line_break) != null) return true;

    for (script_separators) |separator| {
        if (std.mem.find(u8, text, separator) != null) return true;
    }

    return false;
}

fn indented_break(context: *const Context, removed: Span) ?[]const u8 {
    assert(removed.length > 0);
    assert(removed.end() <= context.source.len);

    const text = context.span_text(removed);
    const newline = std.mem.findScalarLast(u8, text, '\n') orelse return null;
    const is_windows = std.mem.endsWith(u8, text[0 .. newline + 1], windows_line_break);
    const start = if (is_windows) newline - 1 else newline;
    const rest = text[newline + 1 ..];
    const indentation = rest.len - std.mem.trimStart(u8, rest, inline_whitespace).len;

    return text[start .. newline + 1 + indentation];
}

fn left_of(context: *const Context, before: Span) u8 {
    assert(before.end() < context.source.len);

    const text = context.span_text(before);
    if (text.len == 0) return ' ';

    const last = text[text.len - 1];
    if (last != '.') return last;

    const tokens = context.tokens_in(before);
    if (tokens.len == 0) return last;

    return if (tokens[tokens.len - 1].kind == .number) '0' else last;
}

fn line_break_of(context: *const Context, removed: Span, next: u32) ?[]const u8 {
    assert(removed.end() <= next);
    assert(next < context.source.len);

    if (context.front.language == .odin) {
        if (!begins_a_statement(context, next)) return null;
    }

    return line_break_in(context, removed);
}

fn script_break(context: *const Context, removed: Span) ?[]const u8 {
    assert(removed.length > 0);
    assert(removed.end() <= context.source.len);

    if (!holds_a_script_break(context.span_text(removed))) return null;

    const line_end = context.line_span(context.line_of(removed.offset)).end();
    if (line_end == context.source.len) return line_break;
    return if (context.source[line_end] == '\r') windows_line_break else line_break;
}
