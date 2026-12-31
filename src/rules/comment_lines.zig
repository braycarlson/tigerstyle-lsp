const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("context.zig");
const Lines = @import("line_deletions.zig").Lines;
const Span = scylla.Span;
const Token = scylla.Token;

pub const Taken = struct {
    is_inside: bool,
    lines: Lines,
};

const Body = union(enum) {
    block: Block,
    run: Run,

    fn holds(body: *const Body, context: *const Context, line: u32) bool {
        assert(line < context.line_count());

        return switch (body.*) {
            .block => |*block| line > block.lines.first and line < block.lines.last,
            .run => |*run| {
                const start = line_comment_start(context, line) orelse return false;
                return start - context.line_span(line).offset == run.column;
            },
        };
    }

    fn is_empty(body: *const Body, context: *const Context, line: u32) bool {
        assert(line < context.line_count());

        if (!body.holds(context, line)) return false;

        const text = std.mem.trim(u8, context.line_text(line), scan.ascii_whitespace);

        return switch (body.*) {
            .block => text.len == 0 or std.mem.eql(u8, text, line_star),
            .run => std.mem.eql(u8, text, context.grammar.comment_prefix),
        };
    }

    fn ends_at(body: *const Body, context: *const Context, line: u32) bool {
        assert(line < context.line_count());

        return switch (body.*) {
            .block => |*block| line + 1 == block.lines.last and block.closes_bare(context),
            .run => line + 1 == context.line_count() or !body.holds(context, line + 1),
        };
    }

    fn starts_at(body: *const Body, context: *const Context, line: u32) bool {
        assert(line < context.line_count());

        return switch (body.*) {
            .block => |*block| line == block.lines.first + 1 and block.opens_bare(context),
            .run => line == 0 or !body.holds(context, line - 1),
        };
    }

    fn ends_empty(body: *const Body, context: *const Context, from: u32) bool {
        assert(body.holds(context, from));

        var line = from;

        for (from..context.line_count()) |_| {
            if (body.ends_at(context, line)) return body.is_empty(context, line);
            if (!body.holds(context, line)) return false;

            line += 1;
        }

        return false;
    }

    fn starts_empty(body: *const Body, context: *const Context, from: u32) bool {
        assert(body.holds(context, from));

        var line = from;

        for (0..from + 1) |_| {
            if (body.starts_at(context, line)) return body.is_empty(context, line);
            if (!body.holds(context, line)) return false;

            line -= 1;
        }

        return false;
    }

    fn whole(body: *const Body, reached: Lines) Lines {
        assert(reached.first <= reached.last);

        return switch (body.*) {
            .block => |*block| block.lines,
            .run => reached,
        };
    }
};

const Edge = enum { bottom, middle, top };

const Block = struct {
    comment: Span,
    lines: Lines,

    fn of(context: *const Context, comment: Token) Block {
        assert(comment.kind == .comment);
        assert(comment.end() <= context.source.len);

        return .{
            .comment = comment.span(),
            .lines = .{
                .first = context.line_of(comment.offset),
                .last = context.line_of(comment.end() - 1),
            },
        };
    }

    fn closes_bare(block: *const Block, context: *const Context) bool {
        assert(block.lines.first < block.lines.last);
        assert(block.comment.end() <= context.source.len);

        const start = context.line_span(block.lines.last).offset;
        const text = context.source[start..block.comment.end()];

        return is_bare(text);
    }

    fn opens_bare(block: *const Block, context: *const Context) bool {
        assert(block.lines.first < block.lines.last);
        assert(block.comment.end() <= context.source.len);

        const stop = context.line_span(block.lines.first).end();
        const text = context.source[block.comment.offset..stop];

        return is_bare(text);
    }
};

const Run = struct { column: u32 };
const block_marks = " \t\r/*!";
const doc_mark = "///";
const doc_mark_overrun = "////";
const inner_doc_mark = "//!";
const line_star = "*";

pub fn taken_with(context: *const Context, lines: Lines) Taken {
    assert(lines.first <= lines.last);
    assert(lines.last < context.line_count());

    const alone: Taken = .{ .is_inside = false, .lines = lines };
    const body = body_of(context, lines) orelse return alone;

    for (lines.first..lines.last + 1) |line| {
        if (!body.holds(context, @intCast(line))) return alone;
    }

    const reached: Lines = .{
        .first = lines.first - empty_lines_above(context, &body, lines.first),
        .last = lines.last + empty_lines_below(context, &body, lines.last),
    };

    const opens = body.starts_at(context, reached.first);
    const closes = body.ends_at(context, reached.last);

    if (opens) {
        if (closes) return .{ .is_inside = false, .lines = body.whole(reached) };
    }

    return .{
        .is_inside = body == .block,
        .lines = switch (edge_of(context, &body, &.{
            .closes = closes,
            .opens = opens,
            .reached = reached,
        })) {
            .bottom => .{ .first = reached.first, .last = lines.last },
            .middle => .{
                .first = lines.first,
                .last = lines.last + @min(
                    lines.first - reached.first,
                    reached.last - lines.last,
                ),
            },
            .top => .{ .first = lines.first, .last = reached.last },
        },
    };
}

fn edge_of(
    context: *const Context,
    body: *const Body,
    options: *const struct { closes: bool, opens: bool, reached: Lines },
) Edge {
    assert(options.reached.first <= options.reached.last);
    assert(options.reached.last < context.line_count());

    if (options.opens) {
        return if (body.ends_empty(context, options.reached.last)) .middle else .top;
    }

    if (options.closes) {
        return if (body.starts_empty(context, options.reached.first)) .middle else .bottom;
    }

    return .middle;
}

fn body_of(context: *const Context, lines: Lines) ?Body {
    assert(lines.first <= lines.last);
    assert(lines.last < context.line_count());

    const opening = context.line_span(lines.first);
    const following = context.lexer_index_from(opening.offset);

    if (following > 0) {
        const token = context.tokens[following - 1];

        if (token.kind == .comment) {
            const block: Block = .of(context, token);
            if (block.lines.last > lines.last) return .{ .block = block };
        }
    }

    const start = line_comment_start(context, lines.first) orelse return null;
    return .{ .run = .{ .column = start - opening.offset } };
}

fn line_comment_start(context: *const Context, line: u32) ?u32 {
    assert(line < context.line_count());
    assert(context.grammar.comment_prefix.len > 0);

    const span = context.line_span(line);
    const text = std.mem.trimStart(u8, context.span_text(span), scan.ascii_whitespace);
    if (!is_a_plain_line_comment(context, text)) return null;

    const start = span.end() - @as(u32, @intCast(text.len));
    const index = context.lexer_index_at(start) orelse return null;
    if (context.tokens[index].kind != .comment) return null;

    assert(start >= span.offset);

    return start;
}

fn is_a_plain_line_comment(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);
    assert(context.grammar.comment_prefix.len > 0);

    if (!std.mem.startsWith(u8, text, context.grammar.comment_prefix)) return false;
    if (std.mem.startsWith(u8, text, doc_mark_overrun)) return true;
    if (std.mem.startsWith(u8, text, inner_doc_mark)) return false;
    return !std.mem.startsWith(u8, text, doc_mark);
}

fn is_bare(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    return std.mem.trim(u8, text, block_marks).len == 0;
}

fn empty_lines_above(context: *const Context, body: *const Body, line: u32) u32 {
    assert(line < context.line_count());

    var count: u32 = 0;

    for (0..line) |_| {
        if (!body.is_empty(context, line - count - 1)) break;

        count += 1;
    }

    assert(count <= line);

    return count;
}

fn empty_lines_below(context: *const Context, body: *const Body, line: u32) u32 {
    assert(line < context.line_count());

    var count: u32 = 0;

    for (line + 1..context.line_count()) |_| {
        if (!body.is_empty(context, line + count + 1)) break;

        count += 1;
    }

    assert(line + count < context.line_count());

    return count;
}
