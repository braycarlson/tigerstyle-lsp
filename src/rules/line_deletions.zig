const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("context.zig");
const Diagnostics = scylla.Diagnostics;
const Fixes = scylla.Fixes;
const JavascriptView = scylla.javascript.View;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const comment_lines = @import("comment_lines.zig");
const types = @import("types.zig");
const writes = @import("assertion.zig").writes;

pub const Edit = struct {
    replacement: []const u8 = "",
    span: Span,
};

pub const Lines = struct {
    first: u32,
    last: u32,
};

const Deletion = struct {
    fix_index: u32,
    line_breaks: LineBreaks,
    lines: Lines,
};

const Docstring = enum {
    above_comments,
    adjacent,
    elsewhere,
};

const LineBreaks = struct {
    added: u32,
    removed: u32,

    fn of(context: *const Context, edit: *const Edit) LineBreaks {
        const first = context.line_of(edit.span.offset);
        const last = context.line_of(edit.span.end());

        assert(first <= last);
        assert(edit.replacement.len <= edit_replacement_bytes_max);

        return .{
            .added = @intCast(std.mem.countScalar(u8, edit.replacement, '\n')),
            .removed = last - first,
        };
    }

    fn equals(line_breaks: LineBreaks, other: LineBreaks) bool {
        assert(line_breaks.added <= std.math.maxInt(u32) - other.removed);
        assert(line_breaks.removed <= std.math.maxInt(u32) - other.added);

        const added = line_breaks.added + other.removed;
        const removed = line_breaks.removed + other.added;

        return added == removed;
    }

    fn plus(line_breaks: *const LineBreaks, other: LineBreaks) LineBreaks {
        assert(line_breaks.added <= std.math.maxInt(u32) - other.added);
        assert(line_breaks.removed <= std.math.maxInt(u32) - other.removed);

        return .{
            .added = line_breaks.added + other.added,
            .removed = line_breaks.removed + other.removed,
        };
    }
};

const Run = struct {
    count: u32 = 0,
    deletions: [run_deletions_max]Deletion = undefined,

    fn append(run: *Run, deletion: *const Deletion) void {
        assert(run.count < run_deletions_max);
        assert(deletion.lines.first <= deletion.lines.last);

        run.deletions[run.count] = deletion.*;
        run.count += 1;
    }

    fn previous(run: *const Run) ?Deletion {
        assert(run.count <= run_deletions_max);

        if (run.count == 0) return null;
        return run.deletions[run.count - 1];
    }
};

const Surroundings = struct {
    above: u32,
    below: u32,
    closes: bool,
    continues: bool,
    docstring: Docstring,
    opens: bool,
    parts_a_block: bool,

    fn of(context: *const Context, lines: Lines) Surroundings {
        assert(lines.first <= lines.last);
        assert(lines.last < context.line_count());

        const above = blank_lines_above(context, lines.first);
        const below = blank_lines_below(context, lines.last);
        const line_after = lines.last + below + 1;
        const opens = lines.first == above or opener_on(context, lines.first - above - 1) != null;
        const closes = !holds_a_line(context, line_after) or closer_on(context, line_after) != null;
        const is_at_an_edge = opens or closes;

        var around: Surroundings = .{
            .above = above,
            .below = below,
            .closes = closes,
            .continues = false,
            .docstring = .elsewhere,
            .opens = opens,
            .parts_a_block = false,
        };

        if (is_at_an_edge) return around;

        const neighbors: Lines = .{ .first = lines.first - above - 1, .last = line_after };

        around.continues = line_continues(context, neighbors);
        around.docstring = docstring_before(context, neighbors.first);
        around.parts_a_block = gap_in_a_block(context, neighbors) != null;

        return around;
    }
};

const async_word = "async";
const attribute_mark = "#";
const blank_lines = "\n\n";
const class_word = "class";
const comment_mark = "//";
const container_doc_mark = "//!";
const decorator_mark = "@";
const decorator_names_max: u32 = 32;
const def_word = "def";
const definition_words = [_][]const u8{ decorator_mark, class_word, def_word };
const do_word = "do";
const doc_mark = "///";
const doc_mark_overrun = "////";
const docstring_openers = "\"'rRuU";
const edit_replacement_bytes_max: u32 = windows_blank_lines.len;
const else_word = "else";
const block_continuations = [_][]const u8{ "catch", else_word, "finally" };
const function_word = "fn";
const function_words = [_][]const u8{ async_word, def_word };
const run_deletions_max: u32 = 16;
const switch_arrow = "=>";
const while_word = "while";
const windows_line_break = "\r\n";
const windows_blank_lines = windows_line_break ++ windows_line_break;

pub fn separate(context: *const Context, diagnostics: *const Diagnostics, fixes: *Fixes) void {
    assert(diagnostics.count() <= diagnostics.capacity());
    assert(context.line_count() > 0);

    var run: Run = .{};

    for (diagnostics.slice()) |*held| {
        const fix_index = held.fix orelse continue;
        const later = deletion_of(context, fixes, fix_index) orelse continue;

        if (run.previous()) |previous| {
            if (later.lines.first <= previous.lines.last) continue;

            const above = blank_lines_above(context, later.lines.first);
            const is_adjacent = previous.lines.last + 1 == later.lines.first - above;
            const is_uneven = is_adjacent and removes_unevenly(context, &run, &later);
            const starts_over = is_uneven or !is_adjacent;

            if (is_uneven) {
                fixes.separate(.{ .earlier = previous.fix_index, .later = fix_index });
            }

            if (starts_over) run = .{};
        }

        run.append(&later);
    }
}

fn deletion_of(context: *const Context, fixes: *const Fixes, fix_index: u32) ?Deletion {
    assert(fix_index < fixes.count());

    const held = fixes.at(fix_index);
    const edits = fixes.edits_of(&held);
    if (edits.len != 1) return null;

    const replacement = fixes.replacement_of(&edits[0]);
    if (replacement.len > edit_replacement_bytes_max) return null;
    if (std.mem.trimStart(u8, replacement, scan.ascii_whitespace).len > 0) return null;

    const deleted = context.span_text(edits[0].span);
    const text = std.mem.trimStart(u8, deleted, scan.ascii_whitespace);
    if (text.len == 0) return null;

    const start = edits[0].span.end() - @as(u32, @intCast(text.len));
    const kept = std.mem.trimEnd(u8, text, scan.ascii_whitespace);
    const stop = start + @as(u32, @intCast(kept.len));
    const lines: Lines = .{ .first = context.line_of(start), .last = context.line_of(stop - 1) };
    const before = context.source[context.line_span(lines.first).offset..start];
    const line_end = @max(context.line_span(lines.last).end(), stop);
    const after = context.source[stop..line_end];
    if (std.mem.trimStart(u8, before, scan.ascii_whitespace).len > 0) return null;
    if (std.mem.trimStart(u8, after, scan.ascii_whitespace).len > 0) return null;

    const edit: Edit = .{ .replacement = replacement, .span = edits[0].span };

    return .{ .fix_index = fix_index, .line_breaks = .of(context, &edit), .lines = lines };
}

fn removes_unevenly(context: *const Context, run: *const Run, later: *const Deletion) bool {
    assert(run.count > 0);
    assert(run.deletions[run.count - 1].lines.last < later.lines.first);

    if (run.count == run_deletions_max) return true;

    var cursor = run.count;
    var line_breaks = later.line_breaks;

    for (0..run.count) |_| {
        cursor -= 1;

        const earlier = &run.deletions[cursor];

        line_breaks = line_breaks.plus(earlier.line_breaks);

        const joined = edit_of(context, .{
            .first = earlier.lines.first,
            .last = later.lines.last,
        });

        if (!line_breaks.equals(.of(context, &joined))) return true;
    }

    return false;
}

pub fn edit_of(context: *const Context, deleted: Lines) Edit {
    assert(deleted.first <= deleted.last);
    assert(deleted.last < context.line_count());

    const taken = comment_lines.taken_with(context, deleted);
    const lines = taken.lines;
    if (taken.is_inside) return .{ .span = whole_lines(context, lines) };

    const around: Surroundings = .of(context, lines);

    if (around.parts_a_block) {
        const gap = gap_in_a_block(context, .{
            .first = lines.first - around.above - 1,
            .last = lines.last + around.below + 1,
        });

        if (gap) |span| return .{ .replacement = " ", .span = span };
    }

    if (blank_lines_wanted(context, lines, &around)) |wanted| {
        return edit_leaving(context, lines, &.{ .around = &around, .wanted = wanted });
    }

    return .{ .span = span_of(context, lines, &around) };
}

fn blank_lines_wanted(context: *const Context, lines: Lines, around: *const Surroundings) ?u32 {
    assert(lines.first <= lines.last);
    assert(lines.first >= around.above);

    if (context.front.language != .python) return null;
    if (around.opens) return null;
    if (around.closes) return null;

    const line_after = lines.last + around.below + 1;
    const limit = blank_lines_after_docstring(context, line_after);
    if (around.docstring == .adjacent) return limit;

    const kept = @max(around.above, around.below);

    if (kept == 1) {
        const line_before = lines.first - around.above - 1;

        if (context.line_text(line_before)[0] == '#') {
            if (opens_a_definition(context, line_after)) return 2;
        }
    }

    if (around.docstring == .elsewhere) return null;
    return @min(limit orelse return null, kept);
}

fn edit_leaving(
    context: *const Context,
    lines: Lines,
    options: *const struct { around: *const Surroundings, wanted: u32 },
) Edit {
    const around = options.around;
    const held = around.above + around.below;

    assert(lines.first >= around.above);
    assert(options.wanted <= blank_lines.len);

    if (held < options.wanted) {
        return .{
            .replacement = blank_lines_of(context, .{
                .count = options.wanted - held,
                .line = lines.first,
            }),
            .span = whole_lines(context, lines),
        };
    }

    const excess = held - options.wanted;
    const taken_below = @min(excess, around.below);

    return .{ .span = whole_lines(context, .{
        .first = lines.first - (excess - taken_below),
        .last = lines.last + taken_below,
    }) };
}

fn blank_lines_after_docstring(context: *const Context, line: u32) ?u32 {
    assert(line < context.line_count());
    assert(context.front.language == .python);

    var cursor = line;

    for (line..context.line_count()) |_| {
        if (!holds_a_line(context, cursor)) return null;

        const text = std.mem.trimStart(u8, context.line_text(cursor), scan.ascii_whitespace);
        if (text.len == 0) return null;
        if (text[0] != '#') break;

        cursor += 1;
    }

    if (cursor == context.line_count()) return null;
    return if (opens_a_definition(context, cursor)) 2 else 1;
}

fn blank_lines_of(context: *const Context, options: struct { count: u32, line: u32 }) []const u8 {
    assert(options.line < context.line_count());
    assert(options.count * windows_line_break.len <= windows_blank_lines.len);

    const terminated = context.lines.line_span_terminated(options.line, context.source);
    const text = context.source[terminated.offset..terminated.end()];

    if (std.mem.endsWith(u8, text, windows_line_break)) {
        return windows_blank_lines[0 .. options.count * windows_line_break.len];
    }

    return blank_lines[0..options.count];
}

fn gap_in_a_block(context: *const Context, neighbors: Lines) ?Span {
    assert(neighbors.first < neighbors.last);
    assert(neighbors.last < context.line_count());

    switch (context.front.language) {
        .javascript, .rust, .typescript, .zig => {},
        else => return null,
    }

    const start = written_end(context, neighbors.first);
    if (context.source[start - 1] != '}') return null;

    const brace = context.lexer_index_at(start - 1) orelse return null;
    if (!context.tokens[brace].closes_a_group_or_block()) return null;

    const following = context.significant_from(
        context.line_span(neighbors.last).offset,
    ) orelse return null;

    const token = context.tokens[following];
    if (context.line_of(token.offset) != neighbors.last) return null;

    const is_a_continuation = scan.word_in(&block_continuations, context.text(token)) or
        ends_a_do_loop(context, .{ .brace = brace, .following = following });

    if (!is_a_continuation) return null;

    const before = context.source[context.line_span(neighbors.last).offset..token.offset];
    if (std.mem.trimStart(u8, before, scan.ascii_whitespace).len > 0) return null;
    return Span.between(.{ .start = start, .stop = token.offset });
}

fn ends_a_do_loop(
    context: *const Context,
    options: struct { brace: u32, following: u32 },
) bool {
    assert(options.brace < options.following);
    assert(options.following < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[options.following]), while_word)) {
        return false;
    }

    const opener = context.pairs.partner_of(options.brace) orelse return false;
    const keyword = context.significant_before(opener) orelse return false;
    return std.mem.eql(u8, context.text(context.tokens[keyword]), do_word);
}

fn span_of(context: *const Context, lines: Lines, around: *const Surroundings) Span {
    assert(lines.first <= lines.last);
    assert(lines.last + around.below < context.line_count());

    if (around.opens) {
        const special = if (around.closes)
            emptied_span(context, lines, around)
        else
            definition_span(context, lines, around);

        if (special) |span| return span;
    }

    const is_at_an_edge = around.opens or around.closes;
    const takes_every_blank = is_at_an_edge or around.continues;

    if (takes_every_blank) {
        return whole_lines(context, .{
            .first = lines.first - around.above,
            .last = lines.last + around.below,
        });
    }

    return whole_lines(context, .{
        .first = lines.first,
        .last = lines.last + @min(around.above, around.below),
    });
}

fn definition_span(context: *const Context, lines: Lines, around: *const Surroundings) ?Span {
    assert(lines.first <= lines.last);
    assert(around.opens);
    assert(!around.closes);

    if (!parts_a_definition(context, lines, around)) return null;

    if (around.below > 0) {
        return whole_lines(context, .{
            .first = lines.first - around.above,
            .last = lines.last + around.below - 1,
        });
    }

    if (around.above > 0) {
        return whole_lines(context, .{
            .first = lines.first - around.above + 1,
            .last = lines.last,
        });
    }

    const start = context.line_span(lines.first).offset;
    const stop = written_end(context, lines.last);

    assert(start < stop);

    return Span.between(.{ .start = start, .stop = stop });
}

fn written_end(context: *const Context, line: u32) u32 {
    assert(line < context.line_count());
    assert(!is_blank(context, line));

    const span = context.line_span(line);
    const written = std.mem.trimEnd(u8, context.span_text(span), scan.ascii_whitespace);

    assert(written.len > 0);

    return span.offset + @as(u32, @intCast(written.len));
}

fn whole_lines(context: *const Context, lines: Lines) Span {
    assert(lines.first <= lines.last);
    assert(lines.last < context.line_count());

    const start = context.line_span(lines.first).offset;
    const terminated = context.lines.line_span_terminated(lines.last, context.source);

    assert(start <= terminated.end());

    return Span.between(.{ .start = start, .stop = terminated.end() });
}

fn emptied_span(context: *const Context, lines: Lines, around: *const Surroundings) ?Span {
    assert(lines.first <= lines.last);
    assert(around.opens);
    assert(around.closes);

    const line_after = lines.last + around.below + 1;
    if (lines.first == around.above) return null;
    if (!holds_a_line(context, line_after)) return null;

    const line_before = lines.first - around.above - 1;
    const opener = opener_on(context, line_before) orelse return null;
    const closer = closer_on(context, line_after) orelse return null;

    if (!closes_on_its_line(context, opener)) return null;

    if (opener.end() != written_end(context, line_before)) return null;

    return Span.between(.{ .start = opener.end(), .stop = closer.offset });
}

fn closes_on_its_line(context: *const Context, opener: Token) bool {
    assert(opener.length > 0);
    assert(opener.end() <= context.source.len);

    if (opener.opens_a_group()) return true;
    if (opens_an_element(context, opener)) return true;
    if (opener.kind != .block_start) return false;

    return switch (context.front.language) {
        .javascript, .rust, .typescript, .zig => true,
        else => false,
    };
}

fn parts_a_definition(context: *const Context, lines: Lines, around: *const Surroundings) bool {
    assert(lines.first <= lines.last);
    assert(around.opens);
    assert(!around.closes);

    if (context.front.language != .python) return false;
    if (lines.first == around.above) return false;

    const opener = opener_on(context, lines.first - around.above - 1) orelse return false;
    if (!opener.is_punctuation(.colon)) return false;

    const index = context.lexer_index_at(opener.offset) orelse return false;
    const head = context.text(logical_line_head(context, index) orelse return false);
    if (std.mem.eql(u8, head, class_word)) return false;

    if (around.above + around.below == 0) {
        if (scan.word_in(&function_words, head)) return false;
    }

    return opens_a_definition(context, lines.last + around.below + 1);
}

fn opens_a_definition(context: *const Context, line: u32) bool {
    assert(line < context.line_count());
    assert(context.front.language == .python);

    for (context.tokens_in(context.line_span(line))) |token| {
        if (token.length == 0) continue;
        if (token.kind == .block_start) continue;
        return scan.word_in(&definition_words, context.text(token)) or
            opens_an_async_function(context, token);
    }

    return false;
}

fn opens_an_async_function(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.front.language == .python);

    if (!std.mem.eql(u8, context.text(token), async_word)) return false;

    const following = std.mem.trimStart(u8, context.source[token.end()..], scan.ascii_whitespace);
    return std.mem.startsWith(u8, following, def_word);
}

fn logical_line_head(context: *const Context, index: u32) ?Token {
    assert(index < context.tokens.len);
    assert(context.front.language == .python);

    var head: ?Token = null;
    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        const token = context.tokens[cursor];
        if (token.kind == .newline) break;
        if (token.kind == .block_start) break;
        if (token.kind == .block_end) break;
        if (token.kind != .comment) head = token;
    }

    return head;
}

fn line_continues(context: *const Context, neighbors: Lines) bool {
    assert(neighbors.first < neighbors.last);
    assert(neighbors.last < context.line_count());

    return switch (context.front.language) {
        .go => parts_a_selector(context, neighbors),
        .javascript, .typescript => javascript_line_continues(context, neighbors),
        .python => ends_a_decorator(context, neighbors.first),
        .rust => rust_line_continues(context, neighbors),
        .zig => zig_line_continues(context, neighbors),
        else => false,
    };
}

fn parts_a_selector(context: *const Context, neighbors: Lines) bool {
    assert(neighbors.first < neighbors.last);
    assert(context.front.language == .go);

    const following = context.significant_from(
        context.line_span(neighbors.last).offset,
    ) orelse return false;

    const ending = context.significant_before(following) orelse return false;
    return context.tokens[ending].is_punctuation(.dot);
}

fn holder_of(context: *const Context, neighbors: Lines) ?View {
    assert(neighbors.first < neighbors.last);
    assert(neighbors.last < context.line_count());

    const following = context.significant_from(
        context.line_span(neighbors.last).offset,
    ) orelse return null;

    const ending = context.significant_before(following) orelse return null;
    const start = context.tokens[ending].offset;
    const owner = writes.owner_at(context, context.tokens[following].offset) orelse return null;
    if (owner.span().offset <= start) return owner;

    var ancestors = owner.ancestors();

    for (0..context.front.node_count()) |_| {
        const ancestor = ancestors.next() orelse return null;
        if (ancestor.span().offset <= start) return ancestor;
    }

    return null;
}

fn docstring_before(context: *const Context, line: u32) Docstring {
    assert(line < context.line_count());

    if (context.front.language != .python) return .elsewhere;

    const opening = context.significant_from(0) orelse return .elsewhere;
    const token = context.tokens[opening];
    if (token.kind != .string) return .elsewhere;

    const text = context.text(token);
    if (std.mem.findAny(u8, text[0..1], docstring_openers) == null) return .elsewhere;

    const line_end = context.line_span(context.line_of(token.end() - 1)).end();
    const following = context.significant_after(opening);
    const statement = if (following) |index| context.tokens[index].offset else context.source.len;
    if (statement < line_end) return .elsewhere;
    if (statement < context.line_span(line).end()) return .elsewhere;
    if (context.line_span(line).end() < token.end()) return .elsewhere;
    return if (context.line_of(token.end() - 1) == line) .adjacent else .above_comments;
}

fn ends_a_decorator(context: *const Context, line: u32) bool {
    assert(line < context.line_count());
    assert(context.front.language == .python);

    const last = context.significant_before(
        context.lexer_index_from(context.line_span(line).end()),
    ) orelse return false;

    if (context.line_of(context.tokens[last].offset) != line) return false;

    const head = logical_line_head(context, last) orelse context.tokens[last];
    return std.mem.eql(u8, context.text(head), decorator_mark);
}

fn javascript_line_continues(context: *const Context, neighbors: Lines) bool {
    assert(neighbors.first < neighbors.last);
    assert(neighbors.last < context.line_count());

    if (ends_a_javascript_decorator(context, neighbors.first)) return true;

    const holder = holder_of(context, neighbors) orelse return false;

    return switch (holder) {
        .javascript => |held| switch (held.kind()) {
            .arguments,
            .array,
            .array_pattern,
            .call_expression,
            .class_body,
            .class_static_block,
            .enum_body,
            .formal_parameters,
            .interface_body,
            .jsx_element,
            .member_expression,
            .object,
            .object_pattern,
            .object_type,
            .program,
            .statement_block,
            .switch_body,
            .switch_case,
            .switch_default,
            => false,
            else => true,
        },
        else => false,
    };
}

fn ends_a_javascript_decorator(context: *const Context, line: u32) bool {
    assert(line < context.line_count());

    var cursor = context.significant_before(
        context.lexer_index_from(context.line_span(line).end()),
    ) orelse return false;

    if (context.line_of(context.tokens[cursor].offset) != line) return false;

    const is_called = context.tokens[cursor].is_punctuation(.paren_close);

    if (is_called) {
        cursor = context.pairs.partner_of(cursor) orelse return false;
    }

    if (!is_called) {
        if (context.tokens[cursor].kind != .identifier) return false;
    }

    for (0..decorator_names_max) |_| {
        cursor = context.significant_before(cursor) orelse return false;

        const token = context.tokens[cursor];
        if (std.mem.eql(u8, context.text(token), decorator_mark)) return true;
        if (token.kind == .identifier) continue;
        if (!token.is_punctuation(.dot)) return false;
    }

    return false;
}

fn rust_line_continues(context: *const Context, neighbors: Lines) bool {
    assert(neighbors.first < neighbors.last);
    assert(context.front.language == .rust);

    const above = std.mem.trim(u8, context.line_text(neighbors.first), scan.ascii_whitespace);

    assert(above.len > 0);

    if (std.mem.startsWith(u8, above, doc_mark)) {
        if (!is_a_plain_comment(above)) return true;
    }

    if (ends_a_rust_attribute(context, neighbors.first)) return true;

    const holder = holder_of(context, neighbors) orelse return false;

    return switch (holder) {
        .rust => |held| switch (held.kind()) {
            .block,
            .expr_block,
            .expr_match,
            .expr_struct,
            .fields_named,
            .file,
            .item_enum,
            .item_foreign_mod,
            .item_impl,
            .item_mod,
            .item_trait,
            .pat_struct,
            .signature,
            => false,
            .macro => !is_in_braces(context, neighbors),
            else => true,
        },
        else => false,
    };
}

fn ends_a_rust_attribute(context: *const Context, line: u32) bool {
    assert(line < context.line_count());
    assert(context.front.language == .rust);

    const closer = context.lexer_index_at(written_end(context, line) - 1) orelse return false;
    if (!context.tokens[closer].is_punctuation(.bracket_close)) return false;

    const opener = context.pairs.partner_of(closer) orelse return false;
    if (opener == 0) return false;
    return std.mem.eql(u8, context.text(context.tokens[opener - 1]), attribute_mark);
}

fn is_in_braces(context: *const Context, neighbors: Lines) bool {
    assert(neighbors.first < neighbors.last);
    assert(neighbors.last < context.line_count());

    const following = context.significant_from(
        context.line_span(neighbors.last).offset,
    ) orelse return false;

    const opener = types.enclosing_group_opener(context, following) orelse return false;
    return std.mem.eql(u8, context.text(context.tokens[opener]), "{");
}

fn zig_line_continues(context: *const Context, neighbors: Lines) bool {
    assert(neighbors.first < neighbors.last);
    assert(context.front.language == .zig);

    const above = std.mem.trim(u8, context.line_text(neighbors.first), scan.ascii_whitespace);
    const below = std.mem.trim(u8, context.line_text(neighbors.last), scan.ascii_whitespace);

    assert(above.len > 0);
    assert(below.len > 0);

    if (std.mem.startsWith(u8, above, container_doc_mark)) {
        return std.mem.startsWith(u8, below, container_doc_mark);
    }

    if (is_a_plain_comment(below)) return false;
    if (is_a_plain_comment(above)) return false;
    if (std.mem.startsWith(u8, above, doc_mark)) return true;

    const following = context.significant_from(
        context.line_span(neighbors.last).offset,
    ) orelse return false;

    if (std.mem.eql(u8, context.text(context.tokens[following]), switch_arrow)) return true;

    const ending = context.significant_before(following) orelse return false;
    const token = context.tokens[ending];
    if (token.is_punctuation(.semicolon)) return false;
    if (token.is_punctuation(.comma)) return parts_a_joined_list(context, neighbors, ending);
    if (!token.closes_a_group_or_block()) return true;
    if (!std.mem.eql(u8, context.text(token), "}")) return true;
    return std.mem.eql(u8, context.text(context.tokens[following]), else_word);
}

fn is_a_plain_comment(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, comment_mark)) return false;
    if (std.mem.startsWith(u8, text, doc_mark_overrun)) return true;
    if (std.mem.startsWith(u8, text, container_doc_mark)) return false;
    return !std.mem.startsWith(u8, text, doc_mark);
}

fn parts_a_joined_list(context: *const Context, neighbors: Lines, comma: u32) bool {
    assert(neighbors.first < neighbors.last);
    assert(context.tokens[comma].is_punctuation(.comma));

    const opener = types.enclosing_group_opener(context, comma) orelse return false;

    if (!context.tokens[opener].is_punctuation(.paren_open)) {
        const holder = holder_of(context, neighbors) orelse return false;

        return switch (holder) {
            .zig => |held| held.kind() == .@"for",
            else => false,
        };
    }

    if (opens_parameters(context, opener)) return true;

    const closer = context.pairs.partner_of(opener) orelse return false;
    const last = context.significant_before(closer) orelse return false;
    return !context.tokens[last].is_punctuation(.comma);
}

fn opens_parameters(context: *const Context, opener: u32) bool {
    assert(opener < context.tokens.len);
    assert(context.tokens[opener].is_punctuation(.paren_open));

    const callee = context.significant_before(opener) orelse return false;
    if (std.mem.eql(u8, context.text(context.tokens[callee]), function_word)) return true;

    const before = context.significant_before(callee) orelse return false;
    return std.mem.eql(u8, context.text(context.tokens[before]), function_word);
}

fn opener_on(context: *const Context, line: u32) ?Token {
    assert(line < context.line_count());

    const tokens = context.tokens_in(context.line_span(line));
    var cursor = tokens.len;

    for (0..tokens.len) |_| {
        cursor -= 1;

        const token = tokens[cursor];
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (token.is_punctuation(.colon)) return token;
        if (opens_an_element(context, token)) return token;
        return if (token.opens_a_group_or_block()) token else null;
    }

    return null;
}

fn closer_on(context: *const Context, line: u32) ?Token {
    assert(line < context.line_count());

    for (context.tokens_in(context.line_span(line))) |token| {
        if (token.kind == .newline) continue;
        if (token.length == 0) continue;
        if (closes_an_element(context, token)) return token;
        return if (token.closes_a_group_or_block()) token else null;
    }

    return null;
}

fn opens_an_element(context: *const Context, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    if (context.source[token.end() - 1] != '>') return false;

    const tag = tag_at(context, token) orelse return false;
    return tag.kind() == .jsx_opening_element and tag.span().end() == token.end();
}

fn closes_an_element(context: *const Context, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    if (context.source[token.offset] != '<') return false;

    const tag = tag_at(context, token) orelse return false;
    return tag.kind() == .jsx_closing_element and tag.span().offset == token.offset;
}

fn tag_at(context: *const Context, token: Token) ?JavascriptView {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    const held = writes.owner_at(context, token.offset) orelse return null;

    return switch (held) {
        .javascript => |tag| tag,
        else => null,
    };
}

fn blank_lines_above(context: *const Context, line: u32) u32 {
    assert(line < context.line_count());

    var count: u32 = 0;

    for (0..line) |_| {
        if (!is_blank(context, line - count - 1)) break;

        count += 1;
    }

    assert(count <= line);

    return count;
}

fn blank_lines_below(context: *const Context, line: u32) u32 {
    assert(line < context.line_count());

    var count: u32 = 0;

    for (line + 1..context.line_count()) |_| {
        const below = line + count + 1;
        if (!holds_a_line(context, below)) break;
        if (!is_blank(context, below)) break;

        count += 1;
    }

    assert(line + count < context.line_count());

    return count;
}

fn holds_a_line(context: *const Context, line: u32) bool {
    const count = context.line_count();

    assert(line <= count);

    if (line == count) return false;
    if (line + 1 < count) return true;
    return context.line_span(line).length > 0;
}

fn is_blank(context: *const Context, line: u32) bool {
    assert(line < context.line_count());

    return std.mem.trim(u8, context.line_text(line), scan.ascii_whitespace).len == 0;
}
