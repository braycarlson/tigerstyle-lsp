const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const stream = scylla.stream;
const Category = scylla.View.Category;
const Context = @import("context.zig");
const Enclosures = @import("enclosures.zig");
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

end: ?u32,
header: u32,
start: u32,

const Frame = @This();

pub const Covering = struct {
    frame: Frame,
    view: View,
};

pub const Coverings = struct {
    category_end: u32,
    category_index: u32,
    context: *const Context,
    offset: u32,
    outward: Enclosures.Outward,
    token: u32,

    fn category_enter(frames: *Coverings) void {
        assert(frames.category_index < categories.len);

        const context = frames.context;
        const slot = Enclosures.slot_of(categories[frames.category_index]).?;

        frames.outward = context.enclosures.outward(
            context.front,
            .{ .offset = frames.offset, .slot = slot },
        );

        assert(frames.outward.offset == frames.offset);
    }

    fn covering_next(frames: *Coverings) ?Covering {
        assert(frames.outward.remaining <= frames.outward.positions.len);

        for (0..frames.outward.remaining + 1) |_| {
            const position = frames.outward.next() orelse return null;
            const view = frames.context.view(position);

            assert(view.category() == categories[frames.category_index]);

            if (frames.covering_of(view)) |found| return found;
        }

        return null;
    }

    fn covering_of(frames: *const Coverings, view: View) ?Covering {
        assert(frames.offset == frames.context.tokens[frames.token].offset);
        assert(view.index() < view.node_count());

        const context = frames.context;

        if (!frames.outward.ordered) {
            if (!frames.reaches(view)) return null;
        }

        const frame = of(context, view) orelse return null;
        if (!frame.covers(frames.token)) return null;

        assert(frame.header < context.tokens.len);

        return .{ .frame = frame, .view = view };
    }

    fn reaches(frames: *const Coverings, view: View) bool {
        assert(view.span().end() <= frames.context.source.len);

        const context = frames.context;
        const extent = view.span();
        if (frames.offset < extent.offset) return false;

        const limit = Enclosures.limit_of(
            context.front.language,
            context.lines,
            context.source,
            extent,
        );

        return frames.offset < limit;
    }

    pub fn next(frames: *Coverings) ?Covering {
        assert(frames.category_index < frames.category_end);
        assert(frames.token < frames.context.tokens.len);

        for (0..categories.len) |_| {
            if (frames.covering_next()) |found| return found;
            if (frames.category_index + 1 == frames.category_end) return null;

            frames.category_index += 1;

            frames.category_enter();
        }

        unreachable;
    }
};

const BodyStart = struct {
    inlined: bool,
    start: u32,
};

pub const categories = [_]Category{
    .block,
    .branch,
    .except,
    .function,
    .loop,
    .match,
    .@"struct",
    .@"try",
};

pub const attribute_count_max: u32 = 16;
const attribute_marks = [_][]const u8{ "#", "@" };

comptime {
    assert(attribute_count_max > 0);
    assert(categories.len == 8);
}

pub fn of(context: *const Context, view: View) ?Frame {
    assert(view.span().end() <= context.source.len);
    assert(view.node_count() == context.front.node_count());

    const frames = context.frames orelse return built_of(context, view);
    if (!frames.describes(context.front)) return built_of(context, view);

    switch (frames.at(view.index())) {
        .absent => return null,
        .built => |frame| return frame,
        .unbuilt => {},
    }

    const frame = built_of(context, view);

    frames.record(view.index(), frame);

    return frame;
}

pub fn built_of(context: *const Context, view: View) ?Frame {
    assert(view.span().end() <= context.source.len);

    const header = header_of(context, view);
    if (header >= context.tokens.len) return null;

    const opened = body_start_of(context, view, header) orelse return null;

    assert(opened.start < context.tokens.len);

    if (opened.inlined) return frame_inline(context, view, .{
        .header = header,
        .start = opened.start,
    });

    const frame: Frame = .{
        .end = block_end_of(context, opened.start),
        .header = header,
        .start = opened.start,
    };

    if (frame.end) |end| assert(end > frame.start);

    return frame;
}

fn frame_inline(
    context: *const Context,
    view: View,
    options: struct { header: u32, start: u32 },
) ?Frame {
    assert(view.span().end() <= context.source.len);
    assert(options.header < context.tokens.len);
    assert(options.start < context.tokens.len);

    const limit = context.lexer_index_from(view.span().end());
    if (limit == 0) return null;

    const last = limit - 1;
    const end: ?u32 = if (last < options.start) null else last;

    return .{ .end = end, .header = options.header, .start = options.start };
}

pub fn at_block(context: *const Context, start: u32) Frame {
    assert(start < context.tokens.len);
    assert(context.tokens[start].kind == .block_start);

    const frame: Frame = .{ .end = block_end_of(context, start), .header = start, .start = start };

    if (frame.end) |end| assert(end > start);

    return frame;
}

fn block_end_of(context: *const Context, start: u32) ?u32 {
    assert(start < context.tokens.len);
    assert(context.tokens[start].kind == .block_start);

    if (context.tokens[start].length == 1) {
        const partner = context.pairs.partner_of(start) orelse return null;
        if (partner < start) return null;
        return partner;
    }

    var depth: u32 = 1;

    for (context.tokens[start + 1 ..], start + 1..) |token, index| {
        switch (token.kind) {
            .block_start => depth += 1,
            .block_end => {
                depth -= 1;

                if (depth == 0) return @intCast(index);
            },
            .comment, .identifier, .keyword, .newline, .number, .punctuation, .string => {},
        }
    }

    return null;
}

pub fn covering(context: *const Context, token: u32) Coverings {
    assert(token < context.tokens.len);

    return covering_range(context, .{ .end = categories.len, .start = 0, .token = token });
}

pub fn covering_in(context: *const Context, comptime category: Category, token: u32) Coverings {
    assert(token < context.tokens.len);

    const start = comptime std.mem.findScalar(Category, &categories, category).?;

    return covering_range(context, .{ .end = start + 1, .start = start, .token = token });
}

fn covering_range(
    context: *const Context,
    range: struct { end: u32, start: u32, token: u32 },
) Coverings {
    assert(range.start < range.end);
    assert(range.end <= categories.len);
    assert(range.token < context.tokens.len);

    const token = range.token;

    var frames: Coverings = .{
        .category_end = range.end,
        .category_index = range.start,
        .context = context,
        .offset = context.tokens[token].offset,
        .outward = undefined,
        .token = token,
    };

    frames.category_enter();

    assert(frames.outward.remaining == frames.outward.positions.len);

    return frames;
}

pub fn header_of(context: *const Context, view: View) u32 {
    assert(view.span().end() <= context.source.len);

    const extent = view.span();

    const limit = context.lexer_index_from_hint(.{
        .hint = view.token_end(),
        .offset = extent.end(),
    });

    var index = context.lexer_index_from_hint(.{
        .hint = view.token_start(),
        .offset = extent.offset,
    });

    assert(index <= limit);
    assert(limit <= context.tokens.len);

    for (0..attribute_count_max) |_| {
        if (index >= limit) break;

        index = stream.significant_next(
            context.tokens,
            .{ .from = index, .until = limit },
        ) orelse limit;

        if (index >= limit) break;
        if (!scan.word_in(&attribute_marks, context.text(context.tokens[index]))) break;

        index = attribute_end(context, .{ .index = index, .limit = limit });
    }

    assert(index <= context.tokens.len);

    return index;
}

fn attribute_end(context: *const Context, options: struct { index: u32, limit: u32 }) u32 {
    assert(options.index < options.limit);
    assert(options.limit <= context.tokens.len);

    const next = options.index + 1;

    assert(next <= options.limit);

    if (next < options.limit) {
        if (attribute_group_end(context, next)) |end| return end;
    }

    for (context.tokens[next..options.limit], next..) |token, cursor| {
        if (token.kind == .newline) return @intCast(cursor);
    }

    return options.limit;
}

fn attribute_group_end(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);

    if (!context.tokens[open].opens_a_group()) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close < open) return null;

    assert(context.tokens[close].closes_a_group());

    return close + 1;
}

fn body_start_of(context: *const Context, view: View, header: u32) ?BodyStart {
    assert(view.span().end() <= context.source.len);
    assert(header < context.tokens.len);

    if (context.tokens[header].kind == .block_start) return .{ .inlined = false, .start = header };

    if (view.category() == .block) {
        if (block_start_own(context, view, header)) |found| {
            return .{ .inlined = false, .start = found };
        }
    }

    if (block_start_of_children(context, view, header)) |found| return found;

    switch (view.category()) {
        .branch, .except, .loop, .@"try" => return null,
        else => {},
    }

    const limit = context.lexer_index_from(view.span().end());

    const found = block_start_after(context.tokens, .{
        .header = header,
        .limit = limit,
    }) orelse return null;

    assert(found > header);

    return .{ .inlined = false, .start = found };
}

fn block_start_own(context: *const Context, view: View, header: u32) ?u32 {
    assert(header < context.tokens.len);
    assert(view.category() == .block);

    const limit = if (view.child_first()) |child| child.span().offset else view.span().end();
    const bound = context.lexer_index_from(limit);
    const first = header + 1;

    assert(bound <= context.tokens.len);

    const end = end: {
        if (bound < context.tokens.len) {
            if (context.tokens[bound].kind == .block_start) break :end bound + 1;
        }

        break :end bound;
    };

    if (first < end) {
        for (context.tokens[first..end], first..) |token, index| {
            if (token.kind != .block_start) continue;
            if (opens_a_literal(context.tokens, @intCast(index))) continue;
            return @intCast(index);
        }
    }

    if (context.tokens[header].kind == .keyword) return null;

    return block_start_before(context.tokens, .{ .floor = 0, .from = header });
}

fn block_start_of_children(context: *const Context, view: View, header: u32) ?BodyStart {
    assert(view.span().end() <= context.source.len);
    assert(header < context.tokens.len);

    const offset = view.span().offset;
    var bodies = view.children_of(.block);
    var colon: ?u32 = null;

    for (0..bodies.remaining) |_| {
        const child = bodies.next() orelse break;
        const child_offset = child.span().offset;
        if (child_offset <= offset) continue;

        const at = context.lexer_index_from(child_offset);

        assert(at <= context.tokens.len);

        if (follows_an_else(context, at)) break;

        if (block_start_around(context.tokens, .{ .at = at, .header = header })) |found| {
            if (inside_parens_from(context.tokens, .{
                .header = header,
                .target = found,
            })) continue;

            return .{ .inlined = false, .start = found };
        }

        if (colon == null) colon = colon_before(context.tokens, at);
    }

    const found = colon orelse return null;

    assert(context.tokens[found].is_punctuation(.colon));

    return .{ .inlined = true, .start = found };
}

fn inside_parens_from(tokens: []const Token, options: struct { header: u32, target: u32 }) bool {
    assert(options.header < tokens.len);
    assert(options.target < tokens.len);

    if (options.target <= options.header) return false;

    var depth: u32 = 0;

    for (tokens[options.header + 1 .. options.target]) |token| {
        if (token.is_punctuation(.paren_open)) {
            depth += 1;
        } else if (token.is_punctuation(.paren_close)) {
            depth -|= 1;
        } else {}
    }

    return depth > 0;
}

fn colon_before(tokens: []const Token, at: u32) ?u32 {
    assert(at <= tokens.len);

    if (at == 0) return null;
    if (!tokens[at - 1].is_punctuation(.colon)) return null;
    return at - 1;
}

fn block_start_after(tokens: []const Token, options: struct { header: u32, limit: u32 }) ?u32 {
    assert(options.header < tokens.len);
    assert(options.limit <= tokens.len);

    const first = options.header + 1;
    if (first >= options.limit) return null;

    for (tokens[first..options.limit], first..) |token, index| {
        if (token.kind == .block_start) return @intCast(index);
    }

    return null;
}

fn block_start_around(tokens: []const Token, options: struct { at: u32, header: u32 }) ?u32 {
    assert(options.at <= tokens.len);
    assert(options.header < tokens.len);

    for (tokens[options.at..], options.at..) |token, cursor| {
        switch (token.kind) {
            .block_start => {
                if (opens_a_literal(tokens, @intCast(cursor))) return null;
                return @intCast(cursor);
            },
            .comment, .newline => {},
            .block_end, .identifier, .keyword, .number, .punctuation, .string => break,
        }
    }

    return block_start_before(tokens, .{ .floor = options.header, .from = options.at });
}

fn follows_an_else(context: *const Context, at: u32) bool {
    assert(at <= context.tokens.len);

    const tokens = context.tokens;
    const previous = stream.significant_previous(tokens, at) orelse return false;

    assert(previous < at);

    if (tokens[previous].is_keyword(.branch_else)) return true;
    if (!tokens[previous].is_punctuation(.other)) return false;
    if (!std.mem.eql(u8, context.text(tokens[previous]), "|")) return false;

    const open = capture_open_before(context, previous) orelse return false;
    const before = stream.significant_previous(tokens, open) orelse return false;

    return tokens[before].is_keyword(.branch_else);
}

fn capture_open_before(context: *const Context, close: u32) ?u32 {
    assert(close < context.tokens.len);

    const tokens = context.tokens;
    const limit: u32 = @min(close, 16);

    for (0..limit) |step| {
        const cursor = close - 1 - @as(u32, @intCast(step));
        const token = tokens[cursor];

        if (token.is_punctuation(.other)) {
            if (std.mem.eql(u8, context.text(token), "|")) {
                assert(cursor < close);

                return cursor;
            }
        }

        switch (token.kind) {
            .block_end, .block_start, .keyword, .newline => return null,
            else => {},
        }
    }

    return null;
}

fn opens_a_literal(tokens: []const Token, index: u32) bool {
    assert(index < tokens.len);
    assert(tokens[index].kind == .block_start);

    if (index == 0) return false;
    return tokens[index - 1].is_punctuation(.dot);
}

fn block_start_before(tokens: []const Token, options: struct { floor: u32, from: u32 }) ?u32 {
    assert(options.floor <= tokens.len);

    const ceiling: u32 = @min(options.from, @as(u32, @intCast(tokens.len)));
    if (ceiling <= options.floor) return null;

    for (0..ceiling - options.floor) |step| {
        const cursor = ceiling - 1 - @as(u32, @intCast(step));

        assert(cursor >= options.floor);

        switch (tokens[cursor].kind) {
            .block_start => return cursor,
            .comment, .newline => {},
            .block_end, .identifier, .keyword, .number, .punctuation, .string => return null,
        }
    }

    return null;
}

pub fn body(frame: Frame, tokens: []const Token) []const Token {
    assert(frame.start <= tokens.len);

    const end: u32 = if (frame.end) |last| last + 1 else @intCast(tokens.len);

    assert(frame.start <= end);
    assert(end <= tokens.len);

    return tokens[frame.start..end];
}

pub fn covers(frame: Frame, token: u32) bool {
    assert(token < std.math.maxInt(u32));

    if (frame.end) |last| assert(last >= frame.start);

    if (token < frame.start) return false;

    const end = frame.end orelse return true;

    return token < end;
}

pub fn span(frame: Frame, tokens: []const Token) Span {
    assert(frame.header < tokens.len);

    const start = tokens[frame.header].offset;
    var last: u32 = frame.end orelse @intCast(tokens.len - 1);

    if (last > frame.header) {
        if (tokens[last].kind == .newline) last -= 1;
    }

    assert(last < tokens.len);

    const end = tokens[last].end();

    assert(end >= start);

    return .between(.{ .start = start, .stop = end });
}

pub fn opening_token(frame: Frame, context: *const Context) u32 {
    assert(frame.start < context.tokens.len);
    assert(context.tokens.len > 0);

    const last: u32 = @intCast(context.tokens.len - 1);
    var cursor = @min(frame.header, last);

    for (0..cursor) |_| {
        switch (context.tokens[cursor].kind) {
            .block_start, .comment, .newline => cursor -= 1,
            .block_end, .identifier, .keyword, .number, .punctuation, .string => break,
        }
    }

    assert(cursor <= last);

    return cursor;
}

pub fn opening_line(frame: Frame, context: *const Context) []const u8 {
    assert(frame.start < context.tokens.len);

    const cursor = frame.opening_token(context);
    const line = context.line_of(context.tokens[cursor].offset);
    const text = context.line_text(line);

    assert(cursor <= frame.header);
    assert(std.mem.findScalar(u8, text, '\n') == null);

    return text;
}

pub fn opening_word(frame: Frame, context: *const Context) []const u8 {
    assert(frame.start < context.tokens.len);

    const cursor = frame.opening_token(context);
    const first = stream.line_start_of_token(context.tokens, context.source, cursor);

    assert(cursor <= frame.header);
    assert(first <= cursor);

    return context.text(context.tokens[first]);
}
