const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const coverage = @import("../coverage.zig");
const directives = @import("../directives.zig");
const removals = @import("../removals.zig");
const testing = @import("../testing.zig");
const CodeSet = scylla.rule.CodeSet;
const Context = @import("../context.zig");
const JavascriptKind = scylla.javascript.Kind;
const line_deletions = @import("../line_deletions.zig");
const Regions = scylla.suppress.Regions;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;

const Dropped = struct {
    dead: [joined_bytes_max]u8 = undefined,
    dead_count: u32 = 0,
    dead_length: u32 = 0,
    unknown: [joined_bytes_max]u8 = undefined,
    unknown_count: u32 = 0,
    unknown_length: u32 = 0,

    fn add(dropped: *Dropped, code: []const u8, known: bool) void {
        assert(code.len > 0);
        assert(code.len <= payload_bytes_max);

        const target = if (known) &dropped.dead else &dropped.unknown;
        const length = if (known) &dropped.dead_length else &dropped.unknown_length;
        const count = if (known) &dropped.dead_count else &dropped.unknown_count;
        const separator: []const u8 = if (count.* > 0) ", " else "";

        assert(length.* + separator.len + code.len <= joined_bytes_max);

        @memcpy(target[length.*..][0..separator.len], separator);
        length.* += @intCast(separator.len);

        @memcpy(target[length.*..][0..code.len], code);
        length.* += @intCast(code.len);
        count.* += 1;
    }
};

const JsxBounds = struct {
    close_index: u32,
    open_index: u32,
};

const Removal = struct {
    reopens: bool,
    replacement: []const u8 = "",
    span: Span,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Appreciate, from day one, all compiler warnings at the compiler's " ++
                "strictest setting.\"",
        },
    },
    .code = "TS050",
    .default_on = true,
    .description = "A suppression directive that suppresses nothing is removed, so the " ++
        "remaining ones still mean something.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .preview,
    .name = "unused-suppression",
    .severity = .warning,
    .summary = "Remove a suppression directive that suppresses nothing",
    .url = "",
};

const ascii_whitespace = scylla.scan.ascii_whitespace;
const code_separators = ", \t\n\r";
const comment_line_star = "*";
const empty_braces = "{}";
const joined_bytes_max: u32 = payload_bytes_max * 2;
const payload_bytes_max: u32 = 512;
const reason_mark = "-- ";
const stacked_count_max: u32 = 4;

pub fn run(context: *const Context, sink: *Sink) void {
    assert(std.mem.eql(u8, sink.code_of(), rule.code));
    assert(sink.regions().count() <= sink.regions().capacity());

    report_unused(sink, context);
}

fn report_unused(sink: *Sink, context: *const Context) void {
    const self_index = context.registry.index_of(rule.code).?;

    assert(self_index < CodeSet.rule_count_max);
    assert(sink.regions().count() <= sink.regions().capacity());

    for ([_]bool{ false, true }) |covers_self| {
        report_unused_pass(sink, context, &.{
            .covers_self = covers_self,
            .self_index = self_index,
        });
    }
}

fn report_unused_pass(
    sink: *Sink,
    context: *const Context,
    options: *const struct { covers_self: bool, self_index: u32 },
) void {
    assert(options.self_index < CodeSet.rule_count_max);

    const entry_count = sink.regions().count();

    for (0..entry_count) |step| {
        const index: u32 = entry_count - 1 - @as(u32, @intCast(step));
        const entry = sink.regions().entries.get(index);
        if (entry.codes.contains(options.self_index) != options.covers_self) continue;

        const enabled = context.settings.rules;
        const found = unused_at(sink.regions(), index, enabled) orelse continue;

        sink.suppression_exclude(index);
        defer sink.suppression_include();

        report_unused_one(sink, context, &.{
            .found = &found,
            .judged_in_part = entry.wildcard and !every_rule_ran(context),
        });
    }

    assert(sink.regions().count() == entry_count);
}

fn every_rule_ran(context: *const Context) bool {
    const registry = context.registry;

    assert(registry.count() <= CodeSet.rule_count_max);
    assert(context.source.len <= std.math.maxInt(u32));

    for (registry.slice(), 0..) |*item, index| {
        if (context.settings.rules.contains(@intCast(index))) continue;
        if (coverage.gap_of(item.code, context.front.language) == null) return false;
    }

    return true;
}

fn unused_at(regions: *const Regions, index: u32, enabled: CodeSet) ?Regions.Unused {
    assert(index < regions.count());
    assert(enabled.count() <= CodeSet.rule_count_max);

    const entries = regions.entries.const_slice();
    const entry = entries[index];
    if (entry.kind != .enable) return regions.unused_at(index, enabled);

    var open_codes: CodeSet = .empty;

    for (entries[0..index]) |earlier| {
        switch (earlier.kind) {
            .disable => open_codes = open_codes.union_with(earlier.codes),
            .enable => open_codes = open_codes.difference_with(earlier.codes),
            .file, .line => {},
        }
    }

    const closing = entry.codes.intersect_with(open_codes);

    var whole: Regions.Unused = .{
        .kept = .empty,
        .marker = entry.marker,
        .payload = entry.payload,
        .reason = .closes,
        .span = entry.span,
        .trailing = entry.trailing,
    };

    if (closing.is_empty()) return whole;
    if (entry.wildcard) return null;

    const unopened = entry.codes.difference_with(closing);

    if (entry.unknown) {
        whole.kept = closing;
        whole.reason = .unknown;

        return whole;
    }

    if (unopened.is_empty()) return null;

    whole.kept = closing;

    return whole;
}

fn report_unused_one(
    sink: *Sink,
    context: *const Context,
    options: *const struct { found: *const Regions.Unused, judged_in_part: bool },
) void {
    const found = options.found;

    const text: []const u8 = switch (found.reason) {
        .closes => "the directive closes no region",
        .dead => "the directive suppresses nothing",
        .unknown => "the directive names a code tigerstyle-lsp does not carry",
    };

    if (found.kept.is_empty()) {
        const removed = directive_removal(context, found);

        const applicability: scylla.Fixes.Applicability = if (options.judged_in_part)
            .unsafe
        else
            .safe;

        sink.fix_begin("Remove the unused suppression", applicability, null);

        if (removed.reopens) {
            sink.fix_edit_formatted(removed.span, "{s} ", .{context.grammar.comment_prefix});
        } else {
            sink.fix_edit(removed.span, removed.replacement);
        }

        sink.report_fixed(found.span, text);

        return;
    }

    var listed: [payload_bytes_max]u8 = undefined;

    const length = context.registry.codes_written(&listed, found.kept) catch {
        sink.report(found.span, text);

        return;
    };

    if (found.payload.length > payload_bytes_max) {
        sink.report(found.span, text);

        return;
    }

    var dropped: Dropped = .{};
    var codes = std.mem.tokenizeAny(u8, context.span_text(found.payload), code_separators);

    for (0..found.payload.length) |_| {
        const code = codes.next() orelse break;
        const index = context.registry.index_of(code);

        if (index) |held| {
            if (found.kept.contains(held)) continue;
        }

        dropped.add(code, index != null);
    }

    sink.fix_begin("Drop the codes nothing reports", .safe, null);
    sink.fix_edit(found.payload, listed[0..length]);

    dropped_report(sink, found.span, &dropped, text);
}

fn dropped_report(sink: *Sink, span: Span, dropped: *const Dropped, text: []const u8) void {
    assert(span.length > 0);
    assert(text.len > 0);

    const dead = dropped.dead[0..dropped.dead_length];
    const unknown = dropped.unknown[0..dropped.unknown_length];
    const dead_verb = if (dropped.dead_count == 1) "suppresses" else "suppress";
    const unknown_phrase = if (dropped.unknown_count == 1) "is a code" else "are codes";

    if (dropped.dead_count + dropped.unknown_count == 0) {
        sink.report_fixed(span, text);

        return;
    }

    if (dropped.unknown_count == 0) {
        sink.report_fixed_formatted(span, "{s} {s} nothing here", .{ dead, dead_verb });

        return;
    }

    if (dropped.dead_count == 0) {
        sink.report_fixed_formatted(span, "{s} {s} tigerstyle-lsp does not carry", .{
            unknown,
            unknown_phrase,
        });

        return;
    }

    const both = "{s} {s} nothing here, and {s} {s} tigerstyle-lsp does not carry";

    sink.report_fixed_formatted(span, both, .{ dead, dead_verb, unknown, unknown_phrase });
}

fn directive_removal(
    context: *const Context,
    found: *const Regions.Unused,
) Removal {
    const comment = enclosing_comment(context, found.span);

    assert(comment.offset <= found.marker.offset);
    assert(found.marker.end() <= comment.end());

    const directive = directive_extent(context, found);
    const before = context.source[comment.offset..directive.offset];

    if (!holds_text(before)) {
        const after = context.source[directive.end()..comment.end()];

        if (!holds_text(after)) return whole_comment_removal(context, comment);
    }

    if (lines_inside(context, .{ .comment = comment, .directive = directive })) |lines| {
        return lines_removal(context, lines);
    }

    const prefix = context.grammar.comment_prefix;
    const line = context.line_span(context.line_of(directive.offset));
    const line_end = @max(line.end(), directive.end());
    const rest = context.source[directive.end()..line_end];
    const rest_text = std.mem.trimStart(u8, rest, ascii_whitespace);
    const gap: u32 = @intCast(rest.len - rest_text.len);

    if (rest_text.len == 0) {
        const leading = context.source[line.offset..directive.offset];
        const kept = std.mem.trimEnd(u8, leading, ascii_whitespace);
        const start = line.offset + @as(u32, @intCast(kept.len));
        const removed_span = Span.between(.{ .start = start, .stop = line_end });

        return .{
            .reopens = false,
            .replacement = multiline_partial_break(context, .{
                .comment = comment,
                .removed = removed_span,
            }),
            .span = removed_span,
        };
    }

    const removed = Span.between(.{ .start = directive.offset, .stop = directive.end() + gap });

    if (prefix.len == 0) return .{ .reopens = false, .span = removed };
    if (std.mem.startsWith(u8, rest_text, prefix)) return .{ .reopens = false, .span = removed };

    const opens = std.mem.startsWith(u8, context.span_text(directive), prefix);

    return .{ .reopens = opens, .span = removed };
}

fn lines_inside(
    context: *const Context,
    options: struct { comment: Span, directive: Span },
) ?line_deletions.Lines {
    assert(options.comment.offset <= options.directive.offset);
    assert(options.directive.end() <= options.comment.end());

    const lines: line_deletions.Lines = .{
        .first = context.line_of(options.directive.offset),
        .last = context.line_of(options.directive.end() - 1),
    };

    if (lines.first == context.line_of(options.comment.offset)) return null;
    if (lines.last == context.line_of(options.comment.end() - 1)) return null;

    const before = context.source[context.line_span(lines.first).offset..options.directive.offset];
    const after = context.source[options.directive.end()..context.line_span(lines.last).end()];
    const leading = std.mem.trim(u8, before, ascii_whitespace);
    if (std.mem.trimStart(u8, after, ascii_whitespace).len > 0) return null;
    if (leading.len == 0) return lines;
    return if (std.mem.eql(u8, leading, comment_line_star)) lines else null;
}

fn whole_comment_removal(context: *const Context, comment: Span) Removal {
    assert(comment.length > 0);
    assert(comment.end() <= context.source.len);

    if (directives.jsx_comment_container(context, comment)) |container| {
        return jsx_container_removal(context, container);
    }

    const edit = removals.edit_of(context, comment);

    return .{ .reopens = false, .replacement = edit.replacement, .span = edit.span };
}

fn lines_removal(
    context: *const Context,
    lines: line_deletions.Lines,
) Removal {
    assert(lines.first <= lines.last);
    assert(lines.last < context.line_count());

    const edit = line_deletions.edit_of(context, lines);

    return .{ .reopens = false, .replacement = edit.replacement, .span = edit.span };
}

fn jsx_container_removal(
    context: *const Context,
    container: Span,
) Removal {
    assert(container.length >= 2);
    assert(container.end() <= context.source.len);

    const bounds = jsx_container_bounds(context, container) orelse {
        return .{ .reopens = false, .replacement = empty_braces, .span = container };
    };

    const first = context.line_of(container.offset);
    const opening = context.line_span(first);
    const before = context.source[opening.offset..container.offset];
    const before_text = std.mem.trim(u8, before, ascii_whitespace);

    if (before_text.len == 0) {
        const last = context.line_of(container.end() - 1);
        const closing = context.line_span(last);
        const container_end = @min(container.end(), closing.end());
        const after = context.source[container_end..closing.end()];
        const after_text = std.mem.trimStart(u8, after, ascii_whitespace);

        if (after_text.len == 0) {
            const text_on_both_sides = jsx_has_text_before(context, bounds.open_index) and
                jsx_has_text_after(context, bounds.close_index);

            if (text_on_both_sides) {
                return .{ .reopens = false, .replacement = empty_braces, .span = container };
            }

            return lines_removal(context, .{ .first = first, .last = last });
        }
    }

    const raw_on_both_sides = jsx_has_raw_before(context, bounds.open_index) and
        jsx_has_raw_after(context, bounds.close_index);

    if (raw_on_both_sides) {
        return .{ .reopens = false, .replacement = empty_braces, .span = container };
    }

    return .{ .reopens = false, .span = container };
}

fn jsx_container_bounds(context: *const Context, container: Span) ?JsxBounds {
    assert(container.length >= 2);
    assert(container.end() <= context.source.len);

    const open_index = context.lexer_index_at(container.offset) orelse return null;
    const close_index = context.lexer_index_at(container.end() - 1) orelse return null;
    if (open_index >= close_index) return null;
    if (context.tokens[open_index].kind != .block_start) return null;
    if (context.tokens[close_index].kind != .block_end) return null;

    return .{ .close_index = close_index, .open_index = open_index };
}

fn jsx_has_raw_before(context: *const Context, open_index: u32) bool {
    assert(open_index < context.tokens.len);
    assert(context.tokens[open_index].kind == .block_start);

    var cursor = open_index;
    var stop = context.tokens[open_index].offset;

    for (0..open_index) |_| {
        if (cursor == 0) return true;

        cursor -= 1;

        const token = context.tokens[cursor];
        if (is_jsx_text_token(token)) return true;
        if (token.end() < stop) return true;

        if (token.kind == .block_end) {
            if (jsx_comment_only_open(context, cursor)) |partner| {
                cursor = partner;
                stop = context.tokens[partner].offset;

                continue;
            }
        }

        return false;
    }

    return true;
}

fn jsx_has_raw_after(context: *const Context, close_index: u32) bool {
    assert(close_index < context.tokens.len);
    assert(context.tokens[close_index].kind == .block_end);

    var cursor = close_index + 1;
    var start = context.tokens[close_index].end();

    for (0..context.tokens.len) |_| {
        if (cursor >= context.tokens.len) return true;

        const token = context.tokens[cursor];
        if (is_jsx_text_token(token)) return true;
        if (token.offset > start) return true;

        if (token.kind == .block_start) {
            if (jsx_comment_only_close(context, cursor)) |partner| {
                cursor = partner + 1;
                start = context.tokens[partner].end();

                continue;
            }
        }

        return false;
    }

    return true;
}

fn jsx_has_text_before(context: *const Context, open_index: u32) bool {
    assert(open_index < context.tokens.len);
    assert(context.tokens[open_index].kind == .block_start);

    var cursor = open_index;

    for (0..open_index) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        const token = context.tokens[cursor];

        if (is_jsx_text_token(token)) {
            if (jsx_text_has_content(context.text(token))) return true;

            continue;
        }

        if (token.kind == .block_end) {
            if (jsx_comment_only_open(context, cursor)) |partner| {
                cursor = partner;

                continue;
            }
        }

        return false;
    }

    return false;
}

fn jsx_has_text_after(context: *const Context, close_index: u32) bool {
    assert(close_index < context.tokens.len);
    assert(context.tokens[close_index].kind == .block_end);

    var cursor = close_index + 1;

    for (0..context.tokens.len) |_| {
        if (cursor >= context.tokens.len) return false;

        const token = context.tokens[cursor];

        if (is_jsx_text_token(token)) {
            if (jsx_text_has_content(context.text(token))) return true;

            cursor += 1;

            continue;
        }

        if (token.kind == .block_start) {
            if (jsx_comment_only_close(context, cursor)) |partner| {
                cursor = partner + 1;

                continue;
            }
        }

        return false;
    }

    return false;
}

fn jsx_comment_only_open(context: *const Context, close_index: u32) ?u32 {
    assert(close_index < context.tokens.len);
    assert(context.tokens[close_index].kind == .block_end);

    const open = context.pairs.partner_of(close_index) orelse return null;
    if (open >= close_index) return null;

    for (context.tokens[open + 1 .. close_index]) |token| {
        if (token.kind != .comment) {
            if (token.kind != .newline) return null;
        }
    }

    return open;
}

fn jsx_comment_only_close(context: *const Context, open_index: u32) ?u32 {
    assert(open_index < context.tokens.len);
    assert(context.tokens[open_index].kind == .block_start);

    const close = context.pairs.partner_of(open_index) orelse return null;
    if (close <= open_index) return null;

    for (context.tokens[open_index + 1 .. close]) |token| {
        if (token.kind != .comment) {
            if (token.kind != .newline) return null;
        }
    }

    return close;
}

fn is_jsx_text_token(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(token.offset <= std.math.maxInt(u32));

    if (token.kind == .newline) return true;

    const exact = token.exact_kind(JavascriptKind) orelse return false;
    return exact == .jsx_chars or exact == .jsx_entity;
}

fn jsx_text_has_content(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var index: usize = 0;

    for (0..text.len) |_| {
        if (index >= text.len) break;

        const byte = text[index];
        const is_space = byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';

        if (is_space) {
            index += 1;

            continue;
        }

        const is_separator_head = byte == 0xe2 and index + 2 < text.len and text[index + 1] == 0x80;

        if (is_separator_head) {
            const is_separator = text[index + 2] == 0xa8 or text[index + 2] == 0xa9;

            if (is_separator) {
                index += 3;

                continue;
            }
        }

        return true;
    }

    assert(index == text.len);

    return false;
}

fn multiline_partial_break(
    context: *const Context,
    options: struct { comment: Span, removed: Span },
) []const u8 {
    assert(options.comment.length > 0);
    assert(options.removed.end() <= context.source.len);

    if (options.removed.length == 0) return "";

    const replacement = removals.line_break_in(context, options.removed) orelse return "";
    const first = context.line_of(options.comment.offset);
    const last = context.line_of(options.comment.end() - 1);
    if (context.line_of(options.removed.offset) != first) return "";
    if (context.line_of(options.removed.end() - 1) != last) return "";

    const opening = context.line_span(first);
    const closing = context.line_span(last);
    const comment_end = @min(options.comment.end(), closing.end());
    const before_raw = context.source[opening.offset..options.comment.offset];
    const after_raw = context.source[comment_end..closing.end()];
    const before = std.mem.trim(u8, before_raw, ascii_whitespace);
    const after = std.mem.trim(u8, after_raw, ascii_whitespace);

    if (before.len == 0) return "";
    return if (after.len == 0) "" else replacement;
}

fn directive_extent(context: *const Context, found: *const Regions.Unused) Span {
    const comment = found.span;
    const prefix = context.grammar.comment_prefix;
    var start = found.marker.offset;

    if (prefix.len > 0) {
        const leading = context.source[comment.offset..found.marker.offset];
        const opened = std.mem.trimEnd(u8, leading, ascii_whitespace);

        if (std.mem.endsWith(u8, opened, prefix)) {
            start = comment.offset + @as(u32, @intCast(opened.len - prefix.len));
        }
    }

    const trailing = context.source[found.marker.end()..comment.end()];
    const trailing_text = std.mem.trimStart(u8, trailing, ascii_whitespace);
    const reasoned = std.mem.startsWith(u8, trailing_text, reason_mark);

    const end = if (reasoned)
        reason_text_end(context, comment, found.marker.end())
    else
        found.marker.end();

    assert(start <= found.marker.offset);
    assert(end >= found.marker.end());

    return Span.between(.{ .start = start, .stop = end });
}

fn reason_text_end(context: *const Context, comment: Span, marker_end: u32) u32 {
    assert(comment.length > 0);
    assert(comment.end() <= context.source.len);

    const limit = comment_text_end(context, comment);

    assert(marker_end <= limit);
    assert(limit <= context.source.len);

    const prefix = context.grammar.comment_prefix;
    if (prefix.len == 0) return limit;

    const rest = context.source[marker_end..limit];
    const start = std.mem.find(u8, rest, reason_mark) orelse return limit;
    var cursor = start + reason_mark.len;

    for (0..rest.len) |_| {
        const next = std.mem.findPos(u8, rest, cursor, prefix) orelse return limit;

        if (next > 0) {
            if (is_inline_comment_start(next, &.{ .prefix = prefix, .rest = rest })) {
                const kept = std.mem.trimEnd(u8, rest[0..next], ascii_whitespace);
                const end = marker_end + @as(u32, @intCast(kept.len));

                assert(end <= limit);

                return end;
            }
        }

        cursor = next + prefix.len;
        if (cursor >= rest.len) return limit;
    }

    return limit;
}

fn is_inline_comment_start(
    next: usize,
    options: *const struct { prefix: []const u8, rest: []const u8 },
) bool {
    assert(next > 0);
    assert(next < options.rest.len);
    assert(options.prefix.len > 0);

    switch (options.rest[next - 1]) {
        ' ', '\t' => {},
        else => return false,
    }

    if (!std.mem.eql(u8, options.prefix, "#")) return true;

    const after = next + options.prefix.len;
    if (after >= options.rest.len) return true;
    return !std.ascii.isDigit(options.rest[after]);
}

fn comment_text_end(context: *const Context, comment: Span) u32 {
    assert(comment.length > 0);
    assert(comment.end() <= context.source.len);

    const close = context.grammar.comment_block_close;
    const text = context.span_text(comment);

    if (close.len == 0) return comment.end();
    if (!std.mem.endsWith(u8, text, close)) return comment.end();

    const inner = std.mem.trimEnd(u8, text[0 .. text.len - close.len], ascii_whitespace);
    const end = comment.offset + @as(u32, @intCast(inner.len));

    assert(end < comment.end());

    return end;
}

fn holds_text(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) return true;
    }

    return false;
}

fn enclosing_comment(context: *const Context, span: Span) Span {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    const index = context.lexer_index_from(span.offset);
    const first = index -| 1;
    const last = @min(index + 1, @as(u32, @intCast(context.tokens.len)));

    for (context.tokens[first..last]) |token| {
        if (token.kind != .comment) continue;
        if (token.offset > span.offset) continue;
        if (token.end() >= span.end()) return token.span();
    }

    return span;
}

test "a dead directive leaves the comment it shares" {
    const typed = "value = 1  # type: ignore[attr]  # tigerstyle-ignore: TS999\n";
    const noqa = "value = 1  # tigerstyle-ignore: TS999  # noqa: E501\n";
    const prose = "value = 1  # Keep this; tigerstyle-ignore: TS999\n";
    const reason = "value = 1  # tigerstyle-ignore: TS999 because the depth is bounded\n";

    try expect_fixed(.python, &.{
        .expected = "value = 1  # type: ignore[attr]\n",
        .source = typed,
    });

    try expect_fixed(.python, &.{ .expected = "value = 1  # noqa: E501\n", .source = noqa });
    try expect_fixed(.python, &.{ .expected = "value = 1  # Keep this;\n", .source = prose });

    try expect_fixed(.python, &.{
        .expected = "value = 1  # because the depth is bounded\n",
        .source = reason,
    });

    const block = "fn f() {\n    /* tigerstyle-ignore: TS999\n       the reason */\n" ++
        "    let value = 1;\n}\n";

    const block_fixed = "fn f() {\n    /*\n       the reason */\n    let value = 1;\n}\n";

    try expect_fixed(.rust, &.{ .expected = block_fixed, .source = block });

    const reasoned_noqa = "first = 1  # tigerstyle-ignore: TS999 -- why  # noqa: E501\n";
    const reasoned_type = "first = 1  # tigerstyle-ignore: TS999 -- why # type: ignore\n";
    const reasoned_issue = "first = 1  # tigerstyle-ignore: TS999 -- see #123\n";
    const reasoned_both = "first = 1  # tigerstyle-ignore: TS999 -- see #123  # noqa: E501\n";
    const reasoned_url = "fn f() {\n    let x = 1; // tigerstyle-ignore: TS999 -- https://x\n}\n";
    const keep_noqa = "first = 1  # noqa: E501\n";

    try expect_fixed(.python, &.{ .expected = keep_noqa, .source = reasoned_noqa });

    try expect_fixed(.python, &.{
        .expected = "first = 1  # type: ignore\n",
        .source = reasoned_type,
    });

    try expect_fixed(.python, &.{ .expected = "first = 1\n", .source = reasoned_issue });
    try expect_fixed(.python, &.{ .expected = keep_noqa, .source = reasoned_both });

    try expect_fixed(.rust, &.{
        .expected = "fn f() {\n    let x = 1;\n}\n",
        .source = reasoned_url,
    });
}

const Fixed = struct {
    expected: []const u8,
    source: []const u8,
};

test "a dead directive is removed without the code beside it" {
    const inline_block = "fn f() {\n    /* tigerstyle-ignore: TS999 */ let value = 1;\n}\n";
    const spread = "fn f() {\n    /* tigerstyle-ignore:\n       TS999 */\n    let value = 1;\n}\n";
    const reasoned = "fn f() {\n    let value = 1; // tigerstyle-ignore: TS999 -- vendor code\n}\n";
    const expected = "fn f() {\n    let value = 1;\n}\n";

    try expect_fixed(.rust, &.{ .expected = expected, .source = inline_block });
    try expect_fixed(.rust, &.{ .expected = expected, .source = spread });
    try expect_fixed(.rust, &.{ .expected = expected, .source = reasoned });
}

test "a dead directive on its own line takes the blank lines it would leave" {
    const block = "fn f() void {\n    // tigerstyle-ignore: TS999\n\n    a();\n\n" ++
        "    // tigerstyle-ignore: TS999\n\n    b();\n\n    // tigerstyle-ignore: TS999\n}\n";

    const stacked = "# tigerstyle-ignore: TS999\n# tigerstyle-ignore: TS998\n" ++
        "# tigerstyle-ignore: TS997\n\nvalue = 1\n\n# tigerstyle-ignore: TS999\n\n" ++
        "# tigerstyle-ignore: TS998\n";

    const headed = "with run():\n    # tigerstyle-ignore: TS999\n\n    def stop(): ...\n";

    try expect_fixed(.zig, &.{
        .expected = "fn f() void {\n    a();\n\n    b();\n}\n",
        .source = block,
    });

    try expect_fixed(.python, &.{ .expected = "value = 1\n", .source = stacked });

    try expect_fixed(.python, &.{
        .expected = "with run():\n\n    def stop(): ...\n",
        .source = headed,
    });
}

test "a dead directive takes the blank lines on both sides at the edge of a block" {
    const mark = "// tigerstyle-ignore: TS999\n";

    const rows = [_]Fixed{
        .{
            .expected = "const A = struct {\n    b: B,\n};\n",
            .source = "const A = struct {\n\n    " ++ mark ++ "    b: B,\n};\n",
        },
        .{
            .expected = "const A = struct {\n    b: B,\n};\n",
            .source = "const A = struct {\n\n    " ++ mark ++ "\n    b: B,\n};\n",
        },
        .{
            .expected = "const A = struct {\n    b: B,\n};\n",
            .source = "const A = struct {\n    b: B,\n    " ++ mark ++ "\n};\n",
        },
        .{
            .expected = "const A = struct {\n    b: B,\n};\n",
            .source = "const A = struct {\n    b: B,\n\n    " ++ mark ++ "\n};\n",
        },
        .{
            .expected = "const a = f(\n    1,\n    2,\n);\n",
            .source = "const a = f(\n\n    " ++ mark ++ "    1,\n    2,\n    " ++ mark ++
                "\n);\n",
        },
    };

    for (&rows) |*row| try expect_fixed(.zig, row);

    for ([_]scylla.Language{ .javascript, .typescript }) |language| {
        try expect_fixed(language, &.{
            .expected = "function a() {}\n",
            .source = "function a() {\n    " ++ mark ++ "}\n",
        });
    }

    try expect_fixed(.rust, &.{
        .expected = "fn a() {}\n",
        .source = "fn a() {\n    " ++ mark ++ "}\n",
    });

    try expect_fixed(.go, &.{
        .expected = "package a\n\nimport (\n\t\"b\"\n)\n",
        .source = "package a\n\nimport (\n\n\t" ++ mark ++ "\t\"b\"\n)\n",
    });

    try expect_fixed(.go, &.{
        .expected = "package a\n\nvar b = []int{\n\t1,\n}\n",
        .source = "package a\n\nvar b = []int{\n\t1,\n\t" ++ mark ++ "\n}\n",
    });
}

test "a dead directive inside a statement leaves no blank line" {
    const mark = "// tigerstyle-ignore: TS999\n";

    const rows = [_]Fixed{
        .{
            .expected = "/// The count.\npub const a = 1;\n",
            .source = "/// The count.\n" ++ mark ++ "\npub const a = 1;\n",
        },
        .{
            .expected = "/// The count.\n/// It is even.\npub const a = 2;\n",
            .source = "/// The count.\n\n" ++ mark ++ "/// It is even.\npub const a = 2;\n",
        },
        .{
            .expected = "//! The file.\n//! It is short.\nconst a = 1;\n",
            .source = "//! The file.\n\n" ++ mark ++ "\n//! It is short.\nconst a = 1;\n",
        },
        .{
            .expected = "//! The file.\n\nconst a = 1;\n",
            .source = "//! The file.\n" ++ mark ++ "\nconst a = 1;\n",
        },
        .{
            .expected = "fn f(\n    a: u8,\n    b: u8,\n) void {}\n",
            .source = "fn f(\n    a: u8,\n    " ++ mark ++ "\n    b: u8,\n) void {}\n",
        },
        .{
            .expected = "const F = fn (\n    a: u8,\n    b: u8,\n) void;\n",
            .source = "const F = fn (\n    a: u8,\n\n    " ++ mark ++ "    b: u8,\n) void;\n",
        },
        .{
            .expected = "const a = if (b)\n    1\nelse\n    2;\n",
            .source = "const a = if (b)\n    1\nelse\n    " ++ mark ++ "\n    2;\n",
        },
        .{
            .expected = "const a = b and\n    c;\n",
            .source = "const a = b and\n\n    " ++ mark ++ "    " ++ mark ++ "\n    c;\n",
        },
        .{
            .expected = "const a = f(\n    1,\n\n    2,\n);\n",
            .source = "const a = f(\n    1,\n    " ++ mark ++ "\n    2,\n);\n",
        },
        .{
            .expected = "const a = switch (b) {\n    1,\n    2,\n    => c,\n};\n",
            .source = "const a = switch (b) {\n    1,\n    2,\n    " ++ mark ++
                "\n    => c,\n};\n",
        },
        .{
            .expected = "const A = enum {\n    a,\n\n    // The last.\n    b,\n};\n",
            .source = "const A = enum {\n    a,\n    " ++ mark ++
                "\n    // The last.\n    b,\n};\n",
        },
    };

    for (&rows) |*row| try expect_fixed(.zig, row);
}

test "a dead directive between a block and its continuation joins them" {
    const mark = "// tigerstyle-ignore: TS999\n";

    const rows = [_]struct { fixed: Fixed, language: scylla.Language }{
        .{ .language = .zig, .fixed = .{
            .expected = "const a = if (b) {\n    c();\n} else {\n    d();\n};\n",
            .source = "const a = if (b) {\n    c();\n}\n" ++ mark ++ "\n" ++ mark ++
                "else {\n    d();\n};\n",
        } },
        .{ .language = .zig, .fixed = .{
            .expected = "const a = if (b) {\n    c();\n} // Why.\nelse {\n    d();\n};\n",
            .source = "const a = if (b) {\n    c();\n} // Why.\n" ++ mark ++
                "\nelse {\n    d();\n};\n",
        } },
        .{ .language = .rust, .fixed = .{
            .expected = "fn a() {\n    if b {\n        c();\n    } else {\n        d();\n" ++
                "    }\n}\n",
            .source = "fn a() {\n    if b {\n        c();\n    }\n    " ++ mark ++
                "    else {\n        d();\n    }\n}\n",
        } },
        .{ .language = .typescript, .fixed = .{
            .expected = "try {\n    a();\n} catch (b) {\n    c();\n} finally {\n    d();\n}\n",
            .source = "try {\n    a();\n}\n" ++ mark ++ "catch (b) {\n    c();\n}\n" ++ mark ++
                "finally {\n    d();\n}\n",
        } },
        .{ .language = .javascript, .fixed = .{
            .expected = "do {\n    a();\n} while (b);\n",
            .source = "do {\n    a();\n}\n" ++ mark ++ "while (b);\n",
        } },
        .{ .language = .javascript, .fixed = .{
            .expected = "if (a) {\n    b();\n}\nwhile (c) {\n    d();\n}\n",
            .source = "if (a) {\n    b();\n}\n" ++ mark ++ "while (c) {\n    d();\n}\n",
        } },
    };

    for (&rows) |*row| try expect_fixed(row.language, &row.fixed);
}

test "a dead directive after an attribute or a decorator leaves no blank line" {
    const mark = "// tigerstyle-ignore: TS999\n";

    const rows = [_]struct { fixed: Fixed, language: scylla.Language }{
        .{ .language = .rust, .fixed = .{
            .expected = "enum A {\n    #[b]\n    C,\n}\n",
            .source = "enum A {\n    #[b]\n    " ++ mark ++ "\n    " ++ mark ++ "    C,\n}\n",
        } },
        .{ .language = .rust, .fixed = .{
            .expected = "/// The first.\nfn a() {}\n",
            .source = "/// The first.\n" ++ mark ++ "\nfn a() {}\n",
        } },
        .{ .language = .rust, .fixed = .{
            .expected = "#![a]\n\nfn b() {}\n",
            .source = "#![a]\n" ++ mark ++ "\nfn b() {}\n",
        } },
        .{ .language = .typescript, .fixed = .{
            .expected = "class A {\n    @b.c()\n    d: E;\n\n    f: G;\n}\n",
            .source = "class A {\n    @b.c()\n    " ++ mark ++ "\n    d: E;\n    " ++ mark ++
                "\n    f: G;\n}\n",
        } },
        .{ .language = .typescript, .fixed = .{
            .expected = "a.b();\n\nc();\n",
            .source = "a.b();\n" ++ mark ++ "\nc();\n",
        } },
    };

    for (&rows) |*row| try expect_fixed(row.language, &row.fixed);
}

test "a dead directive leaves a blank line only where the formatter keeps one" {
    const Row = struct {
        head: []const u8,
        keeps: bool,
        language: scylla.Language,
        tail: []const u8,
    };

    const rows = [_]Row{
        .{
            .head = "package p\n\nfunc a() {\n\tb()\n",
            .keeps = true,
            .language = .go,
            .tail = "\tc()\n}\n",
        },
        .{
            .head = "package p\n\nvar a = []int{\n\t1,\n",
            .keeps = true,
            .language = .go,
            .tail = "\t2,\n}\n",
        },
        .{
            .head = "package p\n\nvar a = b.\n",
            .keeps = false,
            .language = .go,
            .tail = "\tc()\n",
        },
        .{
            .head = "a();\n",
            .keeps = true,
            .language = .javascript,
            .tail = "b();\n",
        },
        .{
            .head = "a(\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota,\n",
            .keeps = true,
            .language = .javascript,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota,\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota,\n);\n",
        },
        .{
            .head = "const a = [\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota,\n",
            .keeps = true,
            .language = .javascript,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota,\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota,\n];\n",
        },
        .{
            .head = "class A {\n    b() {}\n",
            .keeps = true,
            .language = .javascript,
            .tail = "    c() {}\n}\n",
        },
        .{
            .head = "const a =\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota +\n",
            .keeps = false,
            .language = .javascript,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota +\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota;\n",
        },
        .{
            .head = "import {\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota,\n",
            .keeps = false,
            .language = .javascript,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota,\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota,\n} from \"a\";\n",
        },
        .{
            .head = "const a = 1,\n",
            .keeps = false,
            .language = .javascript,
            .tail = "    b = 2;\n",
        },
        .{
            .head = "interface A {\n    b: string;\n",
            .keeps = true,
            .language = .typescript,
            .tail = "    c: string;\n}\n",
        },
        .{
            .head = "enum A {\n    B,\n",
            .keeps = true,
            .language = .typescript,
            .tail = "    C,\n}\n",
        },
        .{
            .head = "type A =\n    | alphaBetaGammaDelta1EpsilonZetaEtaThetaIota\n",
            .keeps = false,
            .language = .typescript,
            .tail = "    | alphaBetaGammaDelta2EpsilonZetaEtaThetaIota\n" ++
                "    | alphaBetaGammaDelta3EpsilonZetaEtaThetaIota;\n",
        },
        .{
            .head = "type A = [\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota,\n",
            .keeps = false,
            .language = .typescript,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota,\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota,\n];\n",
        },
        .{
            .head = "function a<\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota,\n",
            .keeps = false,
            .language = .typescript,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota,\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota,\n>() {}\n",
        },
        .{
            .head = "fn a() {\n    b();\n",
            .keeps = true,
            .language = .rust,
            .tail = "    c();\n}\n",
        },
        .{
            .head = "struct A {\n    b: u8,\n",
            .keeps = true,
            .language = .rust,
            .tail = "    c: u8,\n}\n",
        },
        .{
            .head = "fn a(b: u8) {\n    match b {\n        1 => c(),\n",
            .keeps = true,
            .language = .rust,
            .tail = "        _ => d(),\n    }\n}\n",
        },
        .{
            .head = "macro_rules! a {\n    () => {};\n",
            .keeps = true,
            .language = .rust,
            .tail = "    (b) => {};\n}\n",
        },
        .{
            .head = "fn a() {\n    b(\n        alpha_beta_gamma_delta_1_epsilon_zeta_eta_theta,\n",
            .keeps = false,
            .language = .rust,
            .tail = "        alpha_beta_gamma_delta_2_epsilon_zeta_eta_theta,\n" ++
                "        alpha_beta_gamma_delta_3_epsilon_zeta_eta_theta,\n    );\n}\n",
        },
        .{
            .head = "fn a() {\n    let b = [\n" ++
                "        alpha_beta_gamma_delta_1_epsilon_zeta_eta_theta,\n",
            .keeps = false,
            .language = .rust,
            .tail = "        alpha_beta_gamma_delta_2_epsilon_zeta_eta_theta,\n" ++
                "        alpha_beta_gamma_delta_3_epsilon_zeta_eta_theta,\n    ];\n}\n",
        },
        .{
            .head = "fn a() {\n    alpha_beta_gamma_delta_1_epsilon_zeta_eta_theta\n" ++
                "        .alpha_beta_gamma_delta_2_epsilon_zeta_eta_theta()\n",
            .keeps = false,
            .language = .rust,
            .tail = "        .alpha_beta_gamma_delta_3_epsilon_zeta_eta_theta();\n}\n",
        },
        .{
            .head = "fn a<B, C>()\nwhere\n    B: D,\n",
            .keeps = false,
            .language = .rust,
            .tail = "    C: D,\n{\n}\n",
        },
        .{
            .head = "struct A(\n    alphaBetaGammaDelta1EpsilonZetaEtaThetaIota,\n",
            .keeps = false,
            .language = .rust,
            .tail = "    alphaBetaGammaDelta2EpsilonZetaEtaThetaIota,\n" ++
                "    alphaBetaGammaDelta3EpsilonZetaEtaThetaIota,\n);\n",
        },
        .{
            .head = "const A = struct {\n    b: u8,\n",
            .keeps = true,
            .language = .zig,
            .tail = "    c: u8,\n};\n",
        },
        .{
            .head = "//! Says.\n",
            .keeps = true,
            .language = .zig,
            .tail = "const a = 1;\n",
        },
        .{
            .head = "const a = b(\n    1,\n",
            .keeps = true,
            .language = .zig,
            .tail = "    2,\n);\n",
        },
        .{
            .head = "test {\n    a(\n        \\\\b\n    ,\n",
            .keeps = false,
            .language = .zig,
            .tail = "        \\\\c\n    );\n}\n",
        },
        .{
            .head = "test {\n    for (a, b) |\n        c,\n",
            .keeps = false,
            .language = .zig,
            .tail = "        d,\n    | {}\n}\n",
        },
        .{
            .head = "fn a(\n    b: u8,\n",
            .keeps = false,
            .language = .zig,
            .tail = "    c: u8,\n) void {}\n",
        },
        .{
            .head = "//! Says.\n",
            .keeps = false,
            .language = .zig,
            .tail = "//! More.\nconst a = 1;\n",
        },
        .{
            .head = "/// Says.\n",
            .keeps = false,
            .language = .zig,
            .tail = "const a = 1;\n",
        },
        .{
            .head = "const a = b +\n",
            .keeps = false,
            .language = .zig,
            .tail = "    c;\n",
        },
        .{
            .head = "fn a(b: u8) void {\n    if (b > 1)\n",
            .keeps = false,
            .language = .zig,
            .tail = "        c();\n}\n",
        },
    };

    const gpa = std.testing.allocator;
    const mark = "// tigerstyle-ignore: TS999\n";

    for (&rows) |*row| {
        for ([_][]const u8{ "", "\n" }) |above| {
            for ([_][]const u8{ "", "\n" }) |below| {
                const is_apart = row.keeps and above.len + below.len > 0;
                const gap = if (is_apart) "\n" else "";
                const parts = [_][]const u8{ row.head, above, mark, below, row.tail };
                const source = try std.mem.concat(gpa, u8, &parts);
                defer gpa.free(source);

                const expected = try std.mem.concat(gpa, u8, &.{ row.head, gap, row.tail });
                defer gpa.free(expected);

                try expect_fixed(row.language, &.{ .expected = expected, .source = source });
            }
        }
    }
}

test "a dead directive takes the empty comment line that set it apart" {
    const gpa = std.testing.allocator;
    const mark = "tigerstyle-ignore: TS999\n";

    const rows = [_]struct { language: scylla.Language, texts: Fixed }{
        .{ .language = .go, .texts = .{
            .expected = "package p\n\n// A says.\nfunc A() {}\n",
            .source = "package p\n\n// A says.\n//\n// " ++ mark ++ "func A() {}\n",
        } },
        .{ .language = .go, .texts = .{
            .expected = "package p\n\n// A says.\nfunc A() {}\n",
            .source = "package p\n\n// " ++ mark ++ "//\n// A says.\nfunc A() {}\n",
        } },
        .{ .language = .go, .texts = .{
            .expected = "package p\n\n// A says.\n//\n// More.\nfunc A() {}\n",
            .source = "package p\n\n// A says.\n//\n// " ++ mark ++ "//\n// More.\nfunc A() {}\n",
        } },
        .{ .language = .go, .texts = .{
            .expected = "package p\n\n/*\nA says.\n*/\nfunc A() {}\n",
            .source = "package p\n\n/*\nA says.\n\n" ++ mark ++ "*/\nfunc A() {}\n",
        } },
        .{ .language = .go, .texts = .{
            .expected = "package p\n\n/*\nA says.\n*/\nfunc A() {}\n",
            .source = "package p\n\n/*\n" ++ mark ++ "\nA says.\n*/\nfunc A() {}\n",
        } },
        .{ .language = .go, .texts = .{
            .expected = "package p\n\n/*\nA says.\n\nMore.\n*/\nfunc A() {}\n",
            .source = "package p\n\n/*\nA says.\n\n" ++ mark ++ "\nMore.\n*/\nfunc A() {}\n",
        } },
        .{ .language = .typescript, .texts = .{
            .expected = "/**\n * Says.\n */\na();\n",
            .source = "/**\n * Says.\n * " ++ mark ++ " */\na();\n",
        } },
        .{ .language = .typescript, .texts = .{
            .expected = "/**\n * Says.\n */\na();\n",
            .source = "/**\n * " ++ mark ++ " *\n * Says.\n */\na();\n",
        } },
        .{ .language = .javascript, .texts = .{
            .expected = "a();\n",
            .source = "/*\n * " ++ mark ++ " * " ++ mark ++ " */\na();\n",
        } },
        .{ .language = .python, .texts = .{
            .expected = "# Says.\na = 1\n",
            .source = "# Says.\n#\n# " ++ mark ++ "a = 1\n",
        } },
        .{ .language = .python, .texts = .{
            .expected = "#\n# Says.\n#\na = 1\n",
            .source = "#\n# Says.\n#\n# " ++ mark ++ "a = 1\n",
        } },
        .{ .language = .python, .texts = .{
            .expected = "a = 1\n",
            .source = "#\n# " ++ mark ++ "#\na = 1\n",
        } },
        .{ .language = .rust, .texts = .{
            .expected = "/// Says.\nfn a() {}\n",
            .source = "/// Says.\n//\n// " ++ mark ++ "fn a() {}\n",
        } },
    };

    for (&rows) |*row| {
        try expect_fixed(row.language, &row.texts);

        const expected = try std.mem.replaceOwned(u8, gpa, row.texts.expected, "\n", "\r\n");
        defer gpa.free(expected);

        const source = try std.mem.replaceOwned(u8, gpa, row.texts.source, "\n", "\r\n");
        defer gpa.free(source);

        try expect_fixed(row.language, &.{ .expected = expected, .source = source });
    }
}

test "stacked dead directives leave the blank lines of one deletion" {
    const gpa = std.testing.allocator;
    const mark = "// tigerstyle-ignore: TS999\n";

    for (1..stacked_count_max + 1) |count| {
        const pattern_count = @as(usize, 1) << @intCast(count + 1);

        for (0..pattern_count) |pattern| {
            var source: std.ArrayList(u8) = .empty;
            defer source.deinit(gpa);

            try source.appendSlice(gpa, "package p\n");

            for (0..count) |position| {
                if (pattern >> @intCast(position) & 1 == 1) try source.append(gpa, '\n');

                try source.appendSlice(gpa, mark);
            }

            if (pattern >> @intCast(count) & 1 == 1) try source.append(gpa, '\n');

            try source.appendSlice(gpa, "func a() {}\n");

            const gap = if (pattern == 0) "" else "\n";
            const expected = try gpa.print("package p\n{s}func a() {{}}\n", .{gap});
            defer gpa.free(expected);

            try expect_fixed(.go, &.{ .expected = expected, .source = source.items });
        }
    }
}

test "a dead directive after a module docstring leaves one blank line" {
    const mark = "# tigerstyle-ignore: TS999\n";

    const rows = [_]Fixed{
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\nimport a\n",
            .source = "\"\"\"Doc.\"\"\"\n" ++ mark ++ "\n\n" ++ mark ++ "\nimport a\n",
        },
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\n\ndef a(): ...\n",
            .source = "\"\"\"Doc.\"\"\"\n\n" ++ mark ++ "\n\ndef a(): ...\n",
        },
        .{
            .expected = "a = 1\n\n\nb = 1\n",
            .source = "a = 1\n\n\n" ++ mark ++ "\nb = 1\n",
        },
    };

    for (&rows) |*row| try expect_fixed(.python, row);
}

test "a dead directive near a docstring or a comment leaves the blank lines ruff writes" {
    const gpa = std.testing.allocator;
    const mark = "# tigerstyle-ignore: TS999\n";

    const rows = [_]Fixed{
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\n\ndef a(): ...\n",
            .source = "\"\"\"Doc.\"\"\"\n" ++ mark ++ "def a(): ...\n",
        },
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\n\n@a\nclass B: ...\n",
            .source = "\"\"\"Doc.\"\"\"\n" ++ mark ++ "@a\nclass B: ...\n",
        },
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\nimport a\n",
            .source = "\"\"\"Doc.\"\"\"\n\n" ++ mark ++ "import a\n",
        },
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\n# Why.\nimport a\n",
            .source = "\"\"\"Doc.\"\"\"\n" ++ mark ++ "# Why.\nimport a\n",
        },
        .{
            .expected = "\"\"\"Doc.\"\"\"\n\n\n# Why.\ndef a(): ...\n",
            .source = "\"\"\"Doc.\"\"\"\n" ++ mark ++ "# Why.\ndef a(): ...\n",
        },
        .{
            .expected = "\"\"\"Doc.\"\"\"\n# Why.\n\nimport a\n",
            .source = "\"\"\"Doc.\"\"\"\n# Why.\n\n\n" ++ mark ++ "\nimport a\n",
        },
        .{
            .expected = "a = 1\n\n\n# Why.\n\n\ndef b(): ...\n",
            .source = "a = 1\n\n\n# Why.\n" ++ mark ++ "\n\ndef b(): ...\n",
        },
        .{
            .expected = "a = 1\n\n\n# Why.\n\n\ndef b(): ...\n",
            .source = "a = 1\n\n\n# Why.\n\n" ++ mark ++ "def b(): ...\n",
        },
        .{
            .expected = "a = 1\n\n\n# Why.\ndef b(): ...\n",
            .source = "a = 1\n\n\n# Why.\n" ++ mark ++ "def b(): ...\n",
        },
        .{
            .expected = "a = 1\n\n# Why.\n\nb = 1\n",
            .source = "a = 1\n\n# Why.\n\n" ++ mark ++ "b = 1\n",
        },
    };

    for (&rows) |*row| {
        try expect_fixed(.python, row);

        const source = try std.mem.replaceOwned(u8, gpa, row.source, "\n", "\r\n");
        defer gpa.free(source);

        const expected = try std.mem.replaceOwned(u8, gpa, row.expected, "\n", "\r\n");
        defer gpa.free(expected);

        try expect_fixed(.python, &.{ .expected = expected, .source = source });
    }
}

test "a dead directive beside a python definition leaves the blank lines it needs" {
    const mark = "# tigerstyle-ignore: TS999\n";

    const rows = [_]Fixed{
        .{
            .expected = "if a:\n\n    def f(): ...\n",
            .source = "if a:\n    " ++ mark ++ "    def f(): ...\n",
        },
        .{
            .expected = "if a:\n\n    @b\n    def f(): ...\n",
            .source = "if a:\n    " ++ mark ++ "\n    @b\n    def f(): ...\n",
        },
        .{
            .expected = "if a:\n\n    async def f(): ...\n",
            .source = "if a:\n    " ++ mark ++ "    " ++ mark ++ "    async def f(): ...\n",
        },
        .{
            .expected = "def g():\n    def f(): ...\n",
            .source = "def g():\n    " ++ mark ++ "    def f(): ...\n",
        },
        .{
            .expected = "def g():\n\n    def f(): ...\n",
            .source = "def g():\n\n    " ++ mark ++ "    def f(): ...\n",
        },
        .{
            .expected = "class A:\n    def f(self): ...\n",
            .source = "class A:\n    " ++ mark ++ "\n    def f(self): ...\n",
        },
        .{
            .expected = "@a\ndef f(): ...\n",
            .source = "@a\n" ++ mark ++ "\ndef f(): ...\n",
        },
        .{
            .expected = "@a(\n    1,\n)\ndef f(): ...\n",
            .source = "@a(\n    1,\n)\n\n" ++ mark ++ "def f(): ...\n",
        },
        .{
            .expected = "x = a @ b\n\n\ndef f(): ...\n",
            .source = "x = a @ b\n" ++ mark ++ "\n\ndef f(): ...\n",
        },
    };

    for (&rows) |*row| try expect_fixed(.python, row);
}

test "a dead directive in a jsx element takes the blank lines it would leave" {
    const mark = "{/* tigerstyle-ignore: TS999 */}\n";

    try expect_fixed(.javascript, &.{
        .expected = "x = (\n    <p>\n        <a />\n\n        <b />\n    </p>\n);\n",
        .source = "x = (\n    <p>\n        " ++ mark ++ "\n        <a />\n\n        " ++ mark ++
            "\n        <b />\n\n        " ++ mark ++ "    </p>\n);\n",
    });

    try expect_fixed(.javascript, &.{
        .expected = "x = (\n    <>\n        <a />\n    </>\n);\n",
        .source = "x = (\n    <>\n        " ++ mark ++ "\n        <a />\n    </>\n);\n",
    });

    try expect_fixed(.javascript, &.{
        .expected = "x = <p className=\"a\"></p>;\n",
        .source = "x = <p className=\"a\">\n    " ++ mark ++ "</p>;\n",
    });

    try expect_fixed(.javascript, &.{
        .expected = "x = <p>\n    {a > 1}\n    <b />\n</p>;\n",
        .source = "x = <p>\n    {a > 1}\n    " ++ mark ++ "    <b />\n</p>;\n",
    });
}

test "a directive that keeps a code names the codes it drops" {
    const source = "fn f() {\n    // tigerstyle-ignore: TS050, TS998, TS999\n" ++
        "    let value = 1;\n}\n";

    var settings = testing.settings;

    settings.rules = .empty;

    var findings = try testing.analyze_settled(@This(), .rust, source, &settings);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(1, findings.count());

    try std.testing.expectEqualStrings(
        "TS998, TS999 are codes tigerstyle-lsp does not carry",
        findings.message(0),
    );
}

test "a second enable after a closed region reports and is removed" {
    const zig_source = "// tigerstyle-disable: TS050\nfn f() void {}\n" ++
        "// tigerstyle-enable: TS050\n// tigerstyle-enable: TS050\n";

    const python_source = "# tigerstyle-disable: TS050\ndef f():\n    pass\n" ++
        "# tigerstyle-enable: TS050\n# tigerstyle-enable: TS050\n";

    var settings = testing.settings;

    settings.rules = .empty;

    var zig_findings = try testing.analyze_settled(@This(), .zig, zig_source, &settings);
    defer zig_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), zig_findings.count());
    try std.testing.expectEqualStrings("the directive closes no region", zig_findings.message(0));

    var py_findings = try testing.analyze_settled(@This(), .python, python_source, &settings);
    defer py_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), py_findings.count());
    try std.testing.expectEqualStrings("the directive closes no region", py_findings.message(0));
}

test "a second directive in the same comment is scanned and fixed independently" {
    const source = "# tigerstyle-ignore: TS050  # tigerstyle-ignore: TS999\nvalue = 1\n";
    var settings = testing.settings;

    settings.rules = .empty;

    var findings = try testing.analyze_settled(@This(), .python, source, &settings);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    try std.testing.expectEqualStrings(
        "the directive names a code tigerstyle-lsp does not carry",
        findings.message(0),
    );

    try std.testing.expectEqualStrings(
        "# tigerstyle-ignore: TS999",
        findings.span(0).text(source),
    );

    const trailing = "value = 1  # tigerstyle-ignore: TS998  # tigerstyle-ignore: TS999\n";

    try expect_fixed(.python, &.{ .expected = "value = 1\n", .source = trailing });
}

test "a directive for an off rule is quiet while an unknown code reports" {
    const off_only = "fn f() void {\n    // tigerstyle-ignore: TS050\n    return;\n}\n";
    const unknown = "fn f() void {\n    // tigerstyle-ignore: TS999\n    return;\n}\n";
    var settings = testing.settings;

    settings.rules = .empty;

    var quiet = try testing.analyze_settled(@This(), .zig, off_only, &settings);
    defer quiet.deinit();

    try std.testing.expectEqual(@as(u32, 0), quiet.count());

    var reported = try testing.analyze_settled(@This(), .zig, unknown, &settings);
    defer reported.deinit();

    try std.testing.expectEqual(@as(u32, 1), reported.count());
}

test "a removed multi-line javascript directive keeps a line break between code" {
    const declarations = "let a = 1 /* tigerstyle-ignore:\n TS999 */ let b = 2\n";
    const increment = "let a = 1;\nlet b = 2;\na /* tigerstyle-ignore: TS999\n */ ++b\n";
    const restricted = "function f(x) {\n    return /* tigerstyle-ignore: TS999\n */ x\n}\n";
    const crlf = "let a = 1 /* tigerstyle-ignore:\r\n TS999 */ let b = 2\r\n";
    const single_line = "function f(x) {\n    return /* tigerstyle-ignore: TS999 */ x\n}\n";
    const partial = "let a = 1 /* tigerstyle-ignore:\n TS999 keep */ let b = 2\n";

    try expect_fixed(.javascript, &.{
        .expected = "let a = 1\nlet b = 2\n",
        .source = declarations,
    });

    try expect_fixed(.typescript, &.{
        .expected = "let a = 1\nlet b = 2\n",
        .source = declarations,
    });

    try expect_fixed(.javascript, &.{
        .expected = "let a = 1;\nlet b = 2;\na\n++b\n",
        .source = increment,
    });

    try expect_fixed(.javascript, &.{
        .expected = "function f(x) {\n    return\nx\n}\n",
        .source = restricted,
    });

    try expect_fixed(.javascript, &.{
        .expected = "let a = 1\r\nlet b = 2\r\n",
        .source = crlf,
    });

    try expect_fixed(.javascript, &.{
        .expected = "function f(x) {\n    return x\n}\n",
        .source = single_line,
    });

    try expect_fixed(.javascript, &.{
        .expected = "let a = 1 /*\n keep */ let b = 2\n",
        .source = partial,
    });
}

test "TIGER-1669 a removed block directive keeps the go or odin line break it held" {
    const mark = "/* tigerstyle-ignore: TS999";
    const go = "package p\n\nfunc f(x int) int {\n";
    const odin = "package p\n\nf :: proc(x: int) -> int {\n";

    const go_rows = [_]Fixed{
        .{
            .expected = go ++ "\tx = 1\n\tx = 2\n\treturn x\n}\n",
            .source = go ++ "\tx = 1 " ++ mark ++ "\n\t*/ x = 2\n\treturn x\n}\n",
        },
        .{
            .expected = go ++ "\tx++\n\tx++\n\treturn x\n}\n",
            .source = go ++ "\tx++ " ++ mark ++ "\n\t*/ x++\n\treturn x\n}\n",
        },
        .{
            .expected = go ++ "\tfor {\n\t\treturn\n\t\t3\n\t}\n}\n",
            .source = go ++ "\tfor {\n\t\treturn " ++ mark ++ "\n\t\t*/ 3\n\t}\n}\n",
        },
        .{
            .expected = go ++ "\tx = 1 /* why:\n\t*/ x = 2\n\treturn x\n}\n",
            .source = go ++ "\tx = 1 /* why:\n\ttigerstyle-ignore: TS999\n\t*/ x = 2\n" ++
                "\treturn x\n}\n",
        },
        .{
            .expected = go ++ "\tx = 1+ 2\n\treturn x\n}\n",
            .source = go ++ "\tx = 1" ++ mark ++ " */+ 2\n\treturn x\n}\n",
        },
        .{
            .expected = go ++ "\tvar y = 1\n\treturn x + y\n}\n",
            .source = go ++ "\tvar" ++ mark ++ " */y = 1\n\treturn x + y\n}\n",
        },
    };

    const odin_rows = [_]Fixed{
        .{
            .expected = odin ++ "\ty := 1\n\tz := 2\n\treturn y + z\n}\n",
            .source = odin ++ "\ty := 1 " ++ mark ++ "\n\t*/ z := 2\n\treturn y + z\n}\n",
        },
        .{
            .expected = odin ++ "\tdefer g()\n\ty := 2\n\treturn x + y\n}\n",
            .source = odin ++ "\tdefer g() " ++ mark ++ "\n\t*/ y := 2\n\treturn x + y\n}\n",
        },
        .{
            .expected = odin ++ "\treturn x\n}\n",
            .source = odin ++ "\treturn " ++ mark ++ "\n\t*/ x\n}\n",
        },
        .{
            .expected = odin ++ "\ty := x + 2\n\treturn y\n}\n",
            .source = odin ++ "\ty := x + " ++ mark ++ "\n\t*/ 2\n\treturn y\n}\n",
        },
        .{
            .expected = odin ++ "\tif x > 1 { return 1 } else { return 2 }\n}\n",
            .source = odin ++ "\tif x > 1 { return 1 } " ++ mark ++ "\n\t*/ else { return 2 }\n}\n",
        },
    };

    for (&go_rows) |*row| try expect_fixed(.go, row);
    for (&odin_rows) |*row| try expect_fixed(.odin, row);
}

test "a removed jsx directive deletes its empty expression container" {
    const own_line =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            {/* tigerstyle-ignore: TS999 */}\n" ++
        "            <p>hello</p>\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const own_line_expected =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            <p>hello</p>\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const inline_jsx =
        "function View() {\n" ++
        "    return <div><span /> {/* tigerstyle-ignore: TS999 */}</div>;\n" ++
        "}\n";

    const inline_expected =
        "function View() {\n" ++
        "    return <div><span /> </div>;\n" ++
        "}\n";

    const trailing_spaced =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            <span /> {/* tigerstyle-ignore: TS999 */}\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const trailing_spaced_expected =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            <span /> {}\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const trailing_adjacent =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            <span />{/* tigerstyle-ignore: TS999 */}\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const trailing_adjacent_expected =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            <span />\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const object_literal = "const x = {/* tigerstyle-ignore: TS999 */};\n";
    const object_expected = "const x = {};\n";

    try expect_fixed(.javascript, &.{ .expected = own_line_expected, .source = own_line });
    try expect_fixed(.javascript, &.{ .expected = inline_expected, .source = inline_jsx });

    try expect_fixed(.javascript, &.{
        .expected = trailing_spaced_expected,
        .source = trailing_spaced,
    });

    try expect_fixed(.javascript, &.{
        .expected = trailing_adjacent_expected,
        .source = trailing_adjacent,
    });

    try expect_fixed(.javascript, &.{ .expected = object_expected, .source = object_literal });
}

test "a removed jsx directive keeps empty braces when removal would alter jsx text" {
    const inline_after_text =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            text {/* tigerstyle-ignore: TS999 */}\n" ++
        "            <span />\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const inline_after_text_expected =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            text {}\n" ++
        "            <span />\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    const text_both_sides =
        "export function A() {\n" ++
        "    return <p>before {/* tigerstyle-ignore: TS999 */} after</p>;\n" ++
        "}\n";

    const text_both_sides_expected =
        "export function A() {\n" ++
        "    return <p>before {} after</p>;\n" ++
        "}\n";

    const text_lines =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <p>\n" ++
        "            hello\n" ++
        "            {/* tigerstyle-ignore: TS999 */}\n" ++
        "            world\n" ++
        "        </p>\n" ++
        "    );\n" ++
        "}\n";

    const text_lines_expected =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <p>\n" ++
        "            hello\n" ++
        "            {}\n" ++
        "            world\n" ++
        "        </p>\n" ++
        "    );\n" ++
        "}\n";

    const inline_elements =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <p>\n" ++
        "            <b>x</b> {/* tigerstyle-ignore: TS999 */}\n" ++
        "            <i>y</i>\n" ++
        "        </p>\n" ++
        "    );\n" ++
        "}\n";

    const inline_elements_expected =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <p>\n" ++
        "            <b>x</b> {}\n" ++
        "            <i>y</i>\n" ++
        "        </p>\n" ++
        "    );\n" ++
        "}\n";

    const leading_text =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <p>\n" ++
        "            <b>x</b>\n" ++
        "            {/* tigerstyle-ignore: TS999 */} text\n" ++
        "        </p>\n" ++
        "    );\n" ++
        "}\n";

    const leading_text_expected =
        "export function A() {\n" ++
        "    return (\n" ++
        "        <p>\n" ++
        "            <b>x</b>\n" ++
        "            {} text\n" ++
        "        </p>\n" ++
        "    );\n" ++
        "}\n";

    try expect_fixed(.javascript, &.{
        .expected = inline_after_text_expected,
        .source = inline_after_text,
    });

    try expect_fixed(.javascript, &.{
        .expected = text_both_sides_expected,
        .source = text_both_sides,
    });

    try expect_fixed(.javascript, &.{
        .expected = text_lines_expected,
        .source = text_lines,
    });

    try expect_fixed(.javascript, &.{
        .expected = inline_elements_expected,
        .source = inline_elements,
    });

    try expect_fixed(.javascript, &.{
        .expected = leading_text_expected,
        .source = leading_text,
    });
}

test "removing a javascript block comment with unicode line terminators keeps a line break" {
    const ls_declaration = "let a = 1 /* tigerstyle-ignore: TS999\u{2028} */ let b = 2\n";
    const ps_declaration = "let a = 1 /* tigerstyle-ignore: TS999\u{2029} */ let b = 2\n";
    const expected_declaration = "let a = 1\nlet b = 2\n";
    const ls_return =
        "export function f(x) {\n" ++
        "    return /* tigerstyle-ignore: TS999\u{2028} */ x\n" ++
        "}\n";
    const expected_return = "export function f(x) {\n    return\nx\n}\n";

    try expect_fixed(.javascript, &.{ .expected = expected_declaration, .source = ls_declaration });
    try expect_fixed(.javascript, &.{ .expected = expected_declaration, .source = ps_declaration });
    try expect_fixed(.javascript, &.{ .expected = expected_return, .source = ls_return });
}

test "a directive covering its own line does not suppress its own TS050 report" {
    var settings = testing.settings;

    settings.rules = .with_all(1);

    const reported = [_][]const u8{
        "value = 1  # tigerstyle-ignore:\n",
        "value = 1  # tigerstyle-ignore: *\n",
        "value = 1  # tigerstyle-ignore: TS050\n",
        "# tigerstyle-disable:\nvalue = 1\n",
        "# tigerstyle-disable: TS050\nvalue = 1\n",
        "# tigerstyle-file-ignore:\nvalue = 1\n",
        "# tigerstyle-file-ignore: TS050\nvalue = 1\n",
    };

    for (reported) |source| {
        var findings = try testing.analyze_settled(@This(), .python, source, &settings);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
        try std.testing.expectEqualStrings("the directive suppresses nothing", findings.message(0));
    }

    const suppressed = [_][]const u8{
        "# tigerstyle-ignore: TS050\nvalue = 1  # tigerstyle-ignore:\n",
        "# tigerstyle-file-ignore: TS050\nvalue = 1  # tigerstyle-ignore:\n",
        "# tigerstyle-disable: TS050\nvalue = 1  # tigerstyle-ignore:\n",
        "# tigerstyle-file-ignore: TS999\n# tigerstyle-file-ignore: TS050\nvalue = 1\n",
    };

    for (suppressed) |source| {
        var findings = try testing.analyze_settled(@This(), .python, source, &settings);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 0), findings.count());
    }
}

fn expect_fixed(language: scylla.Language, options: *const Fixed) !void {
    assert(language.lexes());
    assert(options.source.len > 0);
    assert(options.expected.len > 0);

    try testing.expect_fixed(
        @This(),
        language,
        &.{ .expected = options.expected, .source = options.source },
        .safe,
    );
}
