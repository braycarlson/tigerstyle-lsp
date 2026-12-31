const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const ascii_whitespace = scylla.scan.ascii_whitespace;
const Context = @import("context.zig");
const Diagnostics = scylla.Diagnostics;
const Document = @import("../linter.zig").Document;
const Fixes = scylla.Fixes;
const JavascriptView = scylla.javascript.View;
const Language = scylla.Language;
const LineIndex = scylla.LineIndex;
const Regions = scylla.suppress.Regions;
const Registry = scylla.rule.Registry;
const Span = scylla.Span;
const Token = scylla.Token;
const log = scylla.log;

pub const Plan = struct {
    diagnostics: *Diagnostics,
    fixes: *Fixes,
    language: ?Language,
    lines: *const LineIndex,
    prefix: []const u8,
    source: []const u8,
    state: ?*const Document.State = null,
    suppressions: *const Regions,
    tokens: []const Token,
    unnamed: []const u8,
};

const Bounds = struct {
    first: u32,
    last: u32,
};

const CodedDirective = struct {
    codes: u128,
    unknown: bool,
    wildcard: bool,
};

const DirectiveCodes = struct {
    offset: u32,
    remaining: u32,
    text: []const u8,

    fn next(codes: *DirectiveCodes) ?Span {
        assert(codes.offset <= codes.text.len);
        assert(codes.remaining <= codes.text.len);

        const length: u32 = @intCast(codes.text.len);
        if (codes.remaining == 0) return null;

        for (0..length) |_| {
            if (codes.offset >= length) break;

            if (!std.ascii.isAlphanumeric(codes.text[codes.offset])) {
                codes.offset += 1;

                continue;
            }

            const start = codes.offset;
            const end = directive_code_end(codes.text, start);

            assert(end > start);

            codes.offset = end;
            codes.remaining -= 1;

            return Span.between(.{ .start = start, .stop = end });
        }

        assert(codes.offset == length);

        return null;
    }
};

const DirectiveKind = struct {
    kind: Regions.Suppression.Kind,
    marker: []const u8,
};

const FileGroup = struct {
    covered_count: u32,
    unsuppressed: u32,
};

const FoundWord = struct {
    length: u32,
    offset: u32,
};

const OpenList = struct {
    length: u32,
    wildcard: bool,
};

const ParsedDirective = struct {
    codes: u128,
    kind: Regions.Suppression.Kind,
    marker: Span,
    payload: Span,
    unknown: bool,
    wildcard: bool,
};

const Placed = struct {
    fix: u32,
    wrapped_last: ?u32 = null,
};

const Planned = union(enum) {
    exhausted,
    placed: Placed,
    unplaced,
};

const PlanState = struct {
    budget: u32,
    file_covered: []const []const u8,
    unsuppressed: u32,
    wrapped_fix: ?u32 = null,
    wrapped_until: ?u32 = null,
};

const annotation_count_max: u32 = 32;
const codes_all: u128 = std.math.maxInt(u128);
const comment_directives_max: u32 = 16;
const comment_form_code = "TS031";
const comment_line_star = '*';
const disable = "tigerstyle-disable:";
const enable = "tigerstyle-enable:";
const file = "tigerstyle-file-ignore:";
const indent_columns: u32 = 4;
const inline_whitespace = " \t\r";
const joined_bytes_max: u32 = 1_024;
const line_marker = "tigerstyle-ignore:";
const list_separators = ", \t\n\r";
const own_line_columns_max: u32 = 80;
const reason_mark = " -- ";
const rule_count_max: u32 = scylla.limits.rule_count_max;
const search_steps_max: u32 = 34;
const uppercase_letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const wildcard_mark = '*';
pub const words = [_][]const u8{ disable, enable, file, line_marker };

comptime {
    for (words) |word| {
        assert(std.mem.startsWith(u8, word, "tigerstyle-"));
        assert(std.mem.endsWith(u8, word, ":"));
    }
}

fn markers_of(annotation: []const u8) Regions.Markers {
    assert(std.mem.findScalar(u8, annotation, '\n') == null);

    return .{
        .annotation = annotation,
        .close = "",
        .disable = disable,
        .enable = enable,
        .file = file,
        .line = line_marker,
        .open = "",
    };
}

pub fn scan(regions: *Regions, context: *const Context, comments: *scylla.ArrayType(Span)) void {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.lines.count() > 0);

    const markers = markers_of(context.grammar.annotation_prefix);
    var split_any = false;

    comments.clear();

    for (context.tokens) |token| {
        if (token.kind != .comment) continue;

        collect_comment_directives(comments, context, token.span(), &split_any) catch |err| {
            switch (err) {
                error.TargetExhausted => {
                    log.line("a file carried more directive comments than are tracked", .{});

                    break;
                },
            }
        };
    }

    regions_scan(regions, context, &markers, comments.const_slice());

    if (split_any) adjust_split_own_lines(regions, context, markers.annotation);

    const scripted = context.front.language == .javascript or context.front.language == .typescript;

    if (scripted) {
        adjust_jsx_own_lines(regions, context);
    }

    if (regions.dropped_count() > 0) {
        log.line("a file carried {d} directives past the {d} tracked; the rest suppress nothing", .{
            regions.dropped_count(),
            regions.capacity(),
        });
    }
}

fn collect_comment_directives(
    comments: *scylla.ArrayType(Span),
    context: *const Context,
    span: Span,
    split_any: *bool,
) Regions.CapacityError!void {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    const text = span.text(context.source);
    const prefix = context.grammar.comment_prefix;
    var positions: [comment_directives_max]u32 = undefined;
    var count: u32 = 0;
    var cursor: u32 = 0;
    var end_previous: u32 = 0;

    for (0..comment_directives_max) |_| {
        const found = next_directive_word(text, cursor) orelse break;

        if (count > 0) {
            const gap = text[end_previous..found.offset];

            if (reason_blocks_split(&.{ .gap = gap, .prefix = prefix })) break;
        }

        positions[count] = found.offset;
        count += 1;
        cursor = found.offset + found.length;
        end_previous = cursor;
    }

    if (count == 0) return;

    if (count == 1) {
        if (comments.full()) return error.TargetExhausted;

        comments.push(span);

        return;
    }

    split_any.* = true;

    try push_split_directives(
        comments,
        span,
        &.{ .prefix = prefix, .text = text },
        positions[0..count],
    );
}

fn push_split_directives(
    comments: *scylla.ArrayType(Span),
    span: Span,
    options: *const struct { prefix: []const u8, text: []const u8 },
    positions: []const u32,
) Regions.CapacityError!void {
    assert(span.length > 0);
    assert(options.text.len == span.length);
    assert(options.prefix.len <= std.math.maxInt(u32));
    assert(positions.len >= 2);
    assert(positions.len <= comment_directives_max);

    var starts: [comment_directives_max]u32 = undefined;

    starts[0] = 0;

    for (1..positions.len) |index| {
        const current = positions[index];

        starts[index] = current;

        if (options.prefix.len > 0) {
            const previous = positions[index - 1];
            const between = std.mem.trimEnd(u8, options.text[previous..current], " \t");

            if (std.mem.endsWith(u8, between, options.prefix)) {
                starts[index] = previous + @as(u32, @intCast(between.len - options.prefix.len));
            }
        }
    }

    for (0..positions.len) |index| {
        const start = starts[index];
        const raw_end: u32 = if (index + 1 < positions.len)
            starts[index + 1]
        else
            @intCast(options.text.len);

        const trimmed_end: u32 = if (index + 1 < positions.len)
            start + @as(u32, @intCast(std.mem.trimEnd(u8, options.text[start..raw_end], " \t").len))
        else
            raw_end;

        const end = @max(trimmed_end, positions[index] + 1);
        if (comments.full()) return error.TargetExhausted;

        comments.push(Span.between(.{ .start = span.offset + start, .stop = span.offset + end }));
    }
}

fn next_directive_word(text: []const u8, from: u32) ?FoundWord {
    assert(from <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var best: ?FoundWord = null;

    for (words) |word| {
        const at = find_position_ignore_case(from, &.{
            .haystack = text,
            .needle = word,
        }) orelse continue;

        const candidate: FoundWord = .{
            .length = @intCast(word.len),
            .offset = at,
        };

        if (best) |held| {
            if (held.offset <= candidate.offset) continue;
        }

        best = candidate;
    }

    return best;
}

fn find_position_ignore_case(
    from: u32,
    options: *const struct { haystack: []const u8, needle: []const u8 },
) ?u32 {
    assert(from <= options.haystack.len);
    assert(options.haystack.len <= std.math.maxInt(u32));

    if (options.needle.len == 0) return null;
    if (options.haystack.len - from < options.needle.len) return null;

    const limit = options.haystack.len - options.needle.len + 1;

    for (from..limit) |offset| {
        if (std.ascii.startsWithIgnoreCase(options.haystack[offset..], options.needle)) {
            return @intCast(offset);
        }
    }

    return null;
}

fn regions_scan(
    regions: *Regions,
    context: *const Context,
    markers: *const Regions.Markers,
    spans: []const Span,
) void {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.lines.count() > 0);

    regions.dropped = 0;
    regions.entries.clear();
    regions.file = .empty;

    for (spans) |comment| {
        assert(comment.end() <= context.source.len);
        assert(comment.length > 0);

        const parsed = directive_parse(comment.text(context.source), context.registry) orelse {
            continue;
        };

        const line = context.lines.line_of(comment.offset);
        const last = context.lines.line_of(comment.end() - 1);
        const leads = span_leads_line(context.source, context.lines, .{
            .line = line,
            .offset = comment.offset,
        });

        const own_line = leads and span_ends_line(context.source, context.lines, .{
            .line = last,
            .offset = comment.end(),
        });

        if (parsed.kind == .file) {
            regions.file = regions.file.union_with(.of_bits(parsed.codes));
        }

        const target = directive_target_line(context, &.{
            .annotation = markers.annotation,
            .kind = parsed.kind,
            .last = last,
            .leads = leads,
            .line = line,
            .own_line = own_line,
        });

        if (regions.entries.full()) {
            regions.dropped += 1;

            continue;
        }

        regions.entries.push(.{
            .codes = .of_bits(parsed.codes),
            .first = @min(target, last + 1),
            .kind = parsed.kind,
            .line = target,
            .marker = parsed.marker.shifted(comment.offset),
            .payload = parsed.payload.shifted(comment.offset),
            .span = comment,
            .trailing = !own_line,
            .unclosed = false,
            .unknown = parsed.unknown,
            .used = .empty,
            .wildcard = parsed.wildcard,
        });
    }

    assert(regions.entries.count() + regions.dropped <= spans.len);
}

fn directive_target_line(
    context: *const Context,
    options: *const struct {
        annotation: []const u8,
        kind: Regions.Suppression.Kind,
        last: u32,
        leads: bool,
        line: u32,
        own_line: bool,
    },
) u32 {
    assert(options.line <= options.last);
    assert(options.last < context.lines.count());

    if (options.kind == .line) {
        if (options.own_line) {
            return split_annotation_skipped(context.lines, &.{
                .from = options.last + 1,
                .prefix = options.annotation,
                .source = context.source,
            });
        }
    }

    if (options.kind == .line) {
        if (options.leads) return options.last;
    }

    return options.line;
}

fn directive_parse(text: []const u8, registry: *const Registry) ?ParsedDirective {
    assert(text.len <= std.math.maxInt(u32));
    assert(registry.count() <= rule_count_max);

    const body = if (std.mem.find(u8, text, reason_mark)) |at| text[0..at] else text;

    const kinds = [_]DirectiveKind{
        .{ .kind = .file, .marker = file },
        .{ .kind = .disable, .marker = disable },
        .{ .kind = .enable, .marker = enable },
        .{ .kind = .line, .marker = line_marker },
    };

    for (kinds) |entry| {
        const start = find_position_ignore_case(0, &.{
            .haystack = body,
            .needle = entry.marker,
        }) orelse continue;

        const word: u32 = start + @as(u32, @intCast(entry.marker.len));
        var open = word;

        for (body[word..]) |byte| {
            if (byte != ' ') break;

            open += 1;
        }

        const rest = body[open..];
        const opened = open_list_of(rest, registry);
        const list = rest[0..opened.length];
        const coded = codes_parse(&opened, list, registry);
        const payload = std.mem.trimEnd(u8, list, ascii_whitespace);
        const end = open + @as(u32, @intCast(list.len));

        assert(end <= body.len);

        return .{
            .codes = coded.codes,
            .kind = entry.kind,
            .marker = Span.between(.{ .start = start, .stop = end }),
            .payload = .{ .offset = open, .length = @intCast(payload.len) },
            .unknown = coded.unknown,
            .wildcard = coded.wildcard,
        };
    }

    return null;
}

fn open_list_of(text: []const u8, registry: *const Registry) OpenList {
    assert(text.len <= std.math.maxInt(u32));
    assert(registry.count() <= rule_count_max);

    var list: OpenList = .{ .length = 0, .wildcard = false };

    for (0..text.len + 1) |_| {
        const start = list_item_start(text, list.length) orelse break;

        if (text[start] == wildcard_mark) {
            if (!stands_alone(text, start)) break;

            list = .{ .length = start + 1, .wildcard = true };

            continue;
        }

        const token_start = if (list.length == 0)
            open_first_start(text, start) orelse break
        else
            start;

        if (!std.ascii.isAlphanumeric(text[token_start])) break;

        const end = directive_code_end(text, token_start);
        const code = text[token_start..end];

        if (registry.index_of(code) == null) {
            if (!is_code_shaped(code)) break;
        }

        assert(end > list.length);

        list.length = end;
    }

    assert(list.length <= text.len);

    return list;
}

fn list_item_start(text: []const u8, from: u32) ?u32 {
    assert(from <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var carries_on = from == 0;
    var cursor = from;

    for (from..text.len) |_| {
        if (cursor == text.len) return null;

        switch (text[cursor]) {
            '\n' => {
                if (!carries_on) return null;

                cursor = line_text_start(text, cursor + 1);
            },
            '\t', '\r', ' ' => cursor += 1,
            ',' => {
                carries_on = true;
                cursor += 1;
            },
            else => {
                assert(cursor >= from);

                return cursor;
            },
        }
    }

    return null;
}

fn line_text_start(text: []const u8, line_start: u32) u32 {
    assert(line_start <= text.len);
    assert(text[line_start - 1] == '\n');

    const rest = std.mem.trimStart(u8, text[line_start..], inline_whitespace);
    const start: u32 = @intCast(text.len - rest.len);
    const is_starred = rest.len > 0 and rest[0] == comment_line_star and stands_alone(text, start);
    const text_start = start + @intFromBool(is_starred);

    assert(text_start >= line_start);

    return text_start;
}

fn stands_alone(text: []const u8, index: u32) bool {
    assert(index < text.len);

    if (index + 1 == text.len) return true;
    return std.mem.findScalar(u8, list_separators, text[index + 1]) != null;
}

fn open_first_start(text: []const u8, start: u32) ?u32 {
    assert(start < text.len);
    assert(text.len <= std.math.maxInt(u32));

    var codes: DirectiveCodes = .{
        .offset = 0,
        .remaining = @intCast(text[start..].len),
        .text = text[start..],
    };

    const first = codes.next() orelse return null;
    const skipped = text[start..][0..first.offset];
    if (std.mem.findAny(u8, skipped, list_separators) != null) return null;

    assert(start + first.offset < text.len);

    return start + first.offset;
}

fn codes_parse(
    list: *const OpenList,
    text: []const u8,
    registry: *const Registry,
) CodedDirective {
    assert(text.len == list.length);
    assert(registry.count() <= rule_count_max);

    if (list.wildcard) return .{ .codes = codes_all, .unknown = false, .wildcard = true };

    var codes: u128 = 0;
    var found = false;
    var unknown = false;

    var iterator: DirectiveCodes = .{
        .offset = 0,
        .remaining = @intCast(text.len),
        .text = text,
    };

    for (0..text.len + 1) |_| {
        const span = iterator.next() orelse break;

        const value = registry.index_of(span.text(text)) orelse {
            unknown = true;

            continue;
        };

        if (value >= rule_count_max) {
            unknown = true;

            continue;
        }

        codes |= @as(u128, 1) << @intCast(value);
        found = true;
    }

    assert(iterator.offset == text.len);

    if (!found) {
        if (!unknown) return .{ .codes = codes_all, .unknown = false, .wildcard = true };
    }

    return .{ .codes = codes, .unknown = unknown, .wildcard = false };
}

fn directive_code_end(text: []const u8, start: u32) u32 {
    assert(start < text.len);
    assert(std.ascii.isAlphanumeric(text[start]));

    var offset = start;

    for (text[start..]) |byte| {
        if (!directive_code_named(byte)) break;

        offset += 1;
    }

    for (start..offset) |_| {
        if (std.ascii.isAlphanumeric(text[offset - 1])) break;

        offset -= 1;
    }

    assert(offset > start);

    return offset;
}

fn directive_code_named(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;

    return switch (byte) {
        '-', '.', '/', '_' => true,
        else => false,
    };
}

fn is_code_shaped(code: []const u8) bool {
    assert(code.len > 0);

    const letters = std.mem.findNone(u8, code, uppercase_letters) orelse return false;
    if (letters == 0) return false;

    for (code[letters..]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

fn reason_blocks_split(options: *const struct { gap: []const u8, prefix: []const u8 }) bool {
    assert(options.gap.len <= std.math.maxInt(u32));
    assert(options.prefix.len <= std.math.maxInt(u32));

    const at = std.mem.find(u8, options.gap, reason_mark) orelse return false;
    const after = options.gap[at + reason_mark.len ..];
    if (options.prefix.len == 0) return true;
    return std.mem.find(u8, after, options.prefix) == null;
}

fn adjust_split_own_lines(regions: *Regions, context: *const Context, annotation: []const u8) void {
    assert(regions.entries.count() <= regions.entries.capacity());
    assert(context.lines.count() > 0);

    for (regions.entries.slice()) |*entry| {
        if (entry.kind != .line) continue;

        const whole = enclosing_comment_span(context, entry.span) orelse continue;

        if (whole.offset == entry.span.offset) {
            if (whole.end() == entry.span.end()) continue;
        }

        const line_first = context.lines.line_of(whole.offset);
        const line_last = context.lines.line_of(whole.end() - 1);

        if (!span_leads_line(context.source, context.lines, .{
            .line = line_first,
            .offset = whole.offset,
        })) continue;

        if (span_ends_line(context.source, context.lines, .{
            .line = line_last,
            .offset = whole.end(),
        })) {
            const target = split_annotation_skipped(context.lines, &.{
                .from = line_last + 1,
                .prefix = annotation,
                .source = context.source,
            });

            entry.line = target;
            entry.first = @min(target, line_last + 1);
            entry.trailing = false;
        } else {
            entry.line = line_last;
            entry.first = line_last;
        }
    }
}

fn adjust_jsx_own_lines(regions: *Regions, context: *const Context) void {
    assert(regions.entries.count() <= regions.entries.capacity());
    assert(context.lines.count() > 0);

    for (regions.entries.slice()) |*entry| {
        const whole = enclosing_comment_span(context, entry.span) orelse continue;
        const container = jsx_comment_container(context, whole) orelse continue;
        const line_first = context.lines.line_of(container.offset);
        const line_last = context.lines.line_of(container.end() - 1);

        if (!span_leads_line(context.source, context.lines, .{
            .line = line_first,
            .offset = container.offset,
        })) continue;

        if (span_ends_line(context.source, context.lines, .{
            .line = line_last,
            .offset = container.end(),
        })) {
            entry.trailing = false;

            if (entry.kind == .line) {
                entry.line = line_last + 1;
                entry.first = line_last + 1;
            }
        } else {
            if (entry.kind == .line) {
                entry.line = line_last;
                entry.first = line_last;
            }
        }
    }
}

pub fn jsx_comment_container(context: *const Context, comment: Span) ?Span {
    assert(comment.length > 0);
    assert(comment.end() <= context.source.len);

    if (context.front.language != .javascript) {
        if (context.front.language != .typescript) return null;
    }

    if (context.front.node_count() == 0) return null;

    const comment_index = context.lexer_index_at(comment.offset) orelse return null;
    const comment_token = context.tokens[comment_index];
    if (comment_token.kind != .comment) return null;
    if (comment_token.end() != comment.end()) return null;
    if (comment_index == 0) return null;
    if (comment_index + 1 >= context.tokens.len) return null;

    const open_index = comment_index - 1;
    const close_index = comment_index + 1;
    if (context.tokens[open_index].kind != .block_start) return null;
    if (context.tokens[close_index].kind != .block_end) return null;

    const owner = js_bracket_owner(context, .{
        .close = close_index,
        .open = open_index,
    }) orelse return null;

    if (owner.kind() != .jsx_expression) return null;

    const node = owner.tree.at(owner.node);
    if (node.token_start != open_index) return null;
    if (node.token_end != close_index + 1) return null;

    const container = Span.between(.{
        .start = context.tokens[open_index].offset,
        .stop = context.tokens[close_index].end(),
    });

    assert(container.offset < comment.offset);
    assert(container.end() > comment.end());

    return container;
}

fn js_bracket_owner(
    context: *const Context,
    pair: struct { close: u32, open: u32 },
) ?JavascriptView {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(pair.open < pair.close);
    assert(context.front.node_count() > 0);

    const root = context.front.root_as(JavascriptView);
    const nodes = root.tree.slice();
    if (nodes.len == 0) return null;
    if (nodes[0].token_start > pair.open) return null;

    var low: u32 = 0;
    var high: u32 = @intCast(nodes.len);

    for (0..search_steps_max) |_| {
        if (low + 1 >= high) break;

        const middle = low + (high - low) / 2;

        if (nodes[middle].token_start <= pair.open) {
            low = middle;
        } else {
            high = middle;
        }
    } else unreachable;

    assert(low < nodes.len);
    assert(nodes[low].token_start <= pair.open);

    var cursor: ?u32 = low;

    for (0..nodes.len) |_| {
        const held = cursor orelse return null;
        if (nodes[held].token_end > pair.close) return root.at(held);

        cursor = root.tree.parent_of(held);
    }

    return null;
}

fn enclosing_comment_span(context: *const Context, span: Span) ?Span {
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

    return null;
}

fn span_leads_line(
    source: []const u8,
    lines: *const LineIndex,
    options: struct { line: u32, offset: u32 },
) bool {
    assert(options.line < lines.count());
    assert(options.offset <= source.len);

    const start = lines.line_span(options.line, source).offset;

    assert(start <= options.offset);

    return std.mem.trim(u8, source[start..options.offset], ascii_whitespace).len == 0;
}

fn span_ends_line(
    source: []const u8,
    lines: *const LineIndex,
    options: struct { line: u32, offset: u32 },
) bool {
    assert(options.line < lines.count());
    assert(options.offset <= source.len);

    const span = lines.line_span(options.line, source);
    const end = span.end();

    assert(span.offset <= options.offset);

    return std.mem.trim(u8, source[@min(options.offset, end)..end], ascii_whitespace).len == 0;
}

fn split_annotation_skipped(
    lines: *const LineIndex,
    options: *const struct { from: u32, prefix: []const u8, source: []const u8 },
) u32 {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.from > 0);
    assert(lines.count() > 0);

    if (options.prefix.len == 0) return options.from;

    var line = options.from;

    for (0..annotation_count_max) |_| {
        if (line >= lines.count()) return options.from;

        const text = lines.line_span(line, options.source).text(options.source);
        const trimmed = std.mem.trimStart(u8, text, ascii_whitespace);
        if (!std.mem.startsWith(u8, trimmed, options.prefix)) return line;

        const walked = split_annotation_walked(options.source, lines, line) orelse {
            return options.from;
        };

        assert(walked > line);

        line = walked;
    }

    return options.from;
}

fn split_annotation_walked(source: []const u8, lines: *const LineIndex, line: u32) ?u32 {
    assert(line < lines.count());
    assert(source.len <= std.math.maxInt(u32));

    var depth: i32 = 0;
    var walked = line;

    for (0..annotation_count_max) |_| {
        if (walked >= lines.count()) return null;

        for (lines.line_span(walked, source).text(source)) |byte| {
            switch (byte) {
                '[', '(' => depth += 1,
                ']', ')' => depth -= 1,
                else => {},
            }
        }

        walked += 1;

        if (depth <= 0) break;
    }

    assert(walked > line);

    return walked;
}

pub fn plan(input: *const Plan) u32 {
    assert(input.prefix.len > 0);
    assert(input.unnamed.len > 0);

    input.fixes.clear();
    input.diagnostics.sort();

    const rows = input.diagnostics.slice();
    var budget: u32 = if (input.suppressions.dropped_count() > 0)
        0
    else
        input.suppressions.capacity() -| input.suppressions.count();

    var file_covered_buffer: [rule_count_max][]const u8 = undefined;
    const file_group = plan_file_group(input, &budget, &file_covered_buffer);

    var state: PlanState = .{
        .budget = budget,
        .file_covered = file_covered_buffer[0..file_group.covered_count],
        .unsuppressed = file_group.unsuppressed,
    };

    var index: u32 = 0;

    for (0..rows.len + 1) |_| {
        if (index >= rows.len) break;

        index = plan_line_group(input, &state, index);
    }

    assert(index == rows.len);
    assert(state.unsuppressed <= rows.len);

    return state.unsuppressed;
}

fn plan_line_group(input: *const Plan, state: *PlanState, start: u32) u32 {
    const rows = input.diagnostics.slice();

    assert(start < rows.len);
    assert(input.lines.count() > 0);

    const target = input.lines.line_of(rows[start].span.offset);
    var codes: [rule_count_max][]const u8 = undefined;
    var code_count: u32 = 0;
    var finding_count: u32 = 0;
    var index = start;

    for (start..rows.len) |_| {
        const held = rows[index];
        if (input.lines.line_of(held.span.offset) != target) break;

        index += 1;

        if (is_file_level(held.span)) continue;
        if (std.mem.eql(u8, held.code, input.unnamed)) continue;
        if (code_listed(state.file_covered, held.code)) continue;

        finding_count += 1;

        if (!code_listed(codes[0..code_count], held.code)) {
            if (code_count < rule_count_max) {
                codes[code_count] = held.code;
                code_count += 1;
            }
        }
    }

    const fix_index = line_group_fix(input, state, &.{
        .codes = codes[0..code_count],
        .finding_count = finding_count,
        .target = target,
    });

    attach_line_group(
        input.diagnostics,
        &.{ .covered = state.file_covered, .unnamed = input.unnamed },
        .{ .end = index, .start = start },
        fix_index,
    );

    assert(index > start);

    return index;
}

fn line_group_fix(
    input: *const Plan,
    state: *PlanState,
    group: *const struct { codes: []const []const u8, finding_count: u32, target: u32 },
) ?u32 {
    assert(group.target < input.lines.count());
    assert(group.codes.len <= rule_count_max);

    if (group.codes.len == 0) return null;

    if (state.wrapped_until) |until| {
        if (group.target <= until) return state.wrapped_fix;
    }

    const planned = plan_line(
        input,
        group.target,
        &.{ .codes = group.codes, .file_covered = state.file_covered },
        &state.budget,
    );

    return switch (planned) {
        .exhausted => blk: {
            state.unsuppressed += group.finding_count;

            break :blk null;
        },
        .placed => |held| blk: {
            if (held.wrapped_last) |last| {
                state.wrapped_fix = held.fix;
                state.wrapped_until = last;
            }

            break :blk held.fix;
        },
        .unplaced => null,
    };
}

fn is_file_level(span: Span) bool {
    assert(span.length <= std.math.maxInt(u32) - span.offset);

    return span.offset == 0 and span.length == 0;
}

fn plan_file_group(
    input: *const Plan,
    budget: *u32,
    covered: *[rule_count_max][]const u8,
) FileGroup {
    assert(input.prefix.len > 0);
    assert(input.unnamed.len > 0);

    const rows = input.diagnostics.slice();
    var code_count: u32 = 0;
    var finding_count: u32 = 0;

    for (rows) |held| {
        if (!is_file_level(held.span)) break;
        if (std.mem.eql(u8, held.code, input.unnamed)) continue;

        finding_count += 1;

        if (!code_listed(covered[0..code_count], held.code)) {
            if (code_count < rule_count_max) {
                covered[code_count] = held.code;
                code_count += 1;
            }
        }
    }

    const planned: Planned = if (code_count > 0)
        plan_file_directive(input, covered[0..code_count], budget)
    else
        .unplaced;

    const fix_index: ?u32 = switch (planned) {
        .exhausted, .unplaced => null,
        .placed => |held| held.fix,
    };

    for (rows, 0..) |held, position| {
        if (!is_file_level(held.span)) break;

        const named = !std.mem.eql(u8, held.code, input.unnamed);

        input.diagnostics.attach(@intCast(position), if (named) fix_index else null);
    }

    return .{
        .covered_count = if (planned == .placed) code_count else 0,
        .unsuppressed = if (planned == .exhausted) finding_count else 0,
    };
}

fn plan_file_directive(
    input: *const Plan,
    codes: []const []const u8,
    budget: *u32,
) Planned {
    assert(codes.len > 0);
    assert(input.lines.count() > 0);

    if (file_directive(input.suppressions)) |entry| {
        return planned_of(.{
            .fix_index = extend_directive(input, &entry, codes),
            .wrapped_last = null,
        });
    }

    if (budget.* == 0) return .exhausted;

    budget.* -= 1;

    var joined_buffer: [joined_bytes_max]u8 = undefined;
    const joined = codes_joined(&joined_buffer, codes);
    const target = file_directive_line(input);
    const eol = line_ending_of(input.lines, input.source, 0);

    input.fixes.open("Suppress the finding", .safe, null);

    if (target < input.lines.count()) {
        const offset = input.lines.line_span(target, input.source).offset;

        input.fixes.edit_formatted(
            .{ .offset = offset, .length = 0 },
            "{s} {s} {s}{s}",
            .{ input.prefix, file, joined, eol },
        ) catch |err| switch (err) {
            error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
        };
    } else {
        const last = input.lines.count() - 1;
        const span_last = input.lines.line_span(last, input.source);
        const terminated_last = input.lines.line_span_terminated(last, input.source);
        const lead = if (span_last.end() == terminated_last.end()) eol else "";

        input.fixes.edit_formatted(
            .{ .offset = terminated_last.end(), .length = 0 },
            "{s}{s} {s} {s}{s}",
            .{ lead, input.prefix, file, joined, eol },
        ) catch |err| switch (err) {
            error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
        };
    }

    return planned_of(.{ .fix_index = input.fixes.close(), .wrapped_last = null });
}

fn file_directive(regions: *const Regions) ?Regions.Suppression {
    assert(regions.entries.count() <= regions.entries.capacity());

    for (regions.entries.const_slice()) |entry| {
        if (entry.kind != .file) continue;
        if (entry.wildcard) continue;
        if (entry.unclosed) continue;
        if (entry.payload.length == 0) continue;
        return entry;
    }

    return null;
}

fn file_directive_line(input: *const Plan) u32 {
    assert(input.lines.count() > 0);
    assert(input.source.len <= std.math.maxInt(u32));

    var target: u32 = 0;

    if (std.mem.startsWith(u8, input.lines.line_span(0, input.source).text(input.source), "#!")) {
        target = 1;
    }

    if (cookie_line(input)) |line| target = @max(target, line + 1);

    assert(target <= 2);
    assert(target <= input.lines.count());

    return target;
}

fn attach_line_group(
    diagnostics: *Diagnostics,
    filter: *const struct { covered: []const []const u8, unnamed: []const u8 },
    range: struct { end: u32, start: u32 },
    fix_index: ?u32,
) void {
    assert(range.start < range.end);
    assert(range.end <= diagnostics.count());
    assert(fix_index != std.math.maxInt(u32));

    const rows = diagnostics.slice();

    for (range.start..range.end) |position| {
        if (is_file_level(rows[position].span)) continue;

        const code = rows[position].code;
        const skipped = std.mem.eql(u8, code, filter.unnamed) or code_listed(filter.covered, code);

        diagnostics.attach(@intCast(position), if (skipped) null else fix_index);
    }
}

fn plan_line(
    input: *const Plan,
    line: u32,
    options: *const struct { codes: []const []const u8, file_covered: []const []const u8 },
    budget: *u32,
) Planned {
    assert(line < input.lines.count());
    assert(options.codes.len > 0);
    assert(options.file_covered.len <= rule_count_max);

    if (covering_directive(input.suppressions, line)) |entry| {
        return planned_of(.{
            .fix_index = extend_directive(input, &entry, options.codes),
            .wrapped_last = null,
        });
    }

    if (comment_run_bounds(input, line)) |bounds| {
        if (comment_run_needs_wrap(input, bounds, &.{
            .codes = options.codes,
            .file_covered = options.file_covered,
        })) {
            return plan_wrap(input, bounds, options.file_covered, budget);
        }
    }

    if (can_append_trailing(input, line)) {
        if (budget.* == 0) return .exhausted;

        budget.* -= 1;

        return planned_of(.{
            .fix_index = append_trailing(input, line, options.codes),
            .wrapped_last = null,
        });
    }

    if (can_precede(input, line)) {
        if (!opens_multi_line_with_findings(input, line, options.file_covered)) {
            if (budget.* == 0) return .exhausted;

            budget.* -= 1;

            return planned_of(.{
                .fix_index = insert_own_line(input, line, options.codes),
                .wrapped_last = null,
            });
        }
    }

    const bounds = wrap_bounds(input, line) orelse return .unplaced;

    return plan_wrap(input, bounds, options.file_covered, budget);
}

fn plan_wrap(
    input: *const Plan,
    bounds: Bounds,
    file_covered: []const []const u8,
    budget: *u32,
) Planned {
    assert(bounds.first <= bounds.last);
    assert(bounds.last < input.lines.count());
    assert(file_covered.len <= rule_count_max);

    var wrapped: [rule_count_max][]const u8 = undefined;
    const wrapped_count = collect_span_codes(input, bounds, file_covered, &wrapped);
    if (wrapped_count == 0) return .unplaced;
    if (budget.* < 2) return .exhausted;

    budget.* -= 2;

    return planned_of(.{
        .fix_index = wrap_region(input, bounds, wrapped[0..wrapped_count]),
        .wrapped_last = bounds.last,
    });
}

fn planned_of(options: struct { fix_index: ?u32, wrapped_last: ?u32 }) Planned {
    assert(options.fix_index != std.math.maxInt(u32));
    assert(options.wrapped_last != std.math.maxInt(u32));

    const held = options.fix_index orelse return .unplaced;

    return .{ .placed = .{ .fix = held, .wrapped_last = options.wrapped_last } };
}

fn opens_multi_line_with_findings(
    input: *const Plan,
    line: u32,
    file_covered: []const []const u8,
) bool {
    assert(line < input.lines.count());
    assert(input.diagnostics.count() <= input.diagnostics.capacity());
    assert(file_covered.len <= rule_count_max);

    const total = input.lines.count();
    if (line + 1 >= total) return false;
    if (can_precede(input, line + 1)) return false;

    var last = line + 1;

    for (0..total - line - 1) |_| {
        if (last + 1 >= total) break;
        if (can_precede(input, last + 1)) break;

        last += 1;
    }

    for (input.diagnostics.slice()) |held| {
        if (is_file_level(held.span)) continue;
        if (std.mem.eql(u8, held.code, input.unnamed)) continue;
        if (code_listed(file_covered, held.code)) continue;

        const target = input.lines.line_of(held.span.offset);
        if (target <= line) continue;
        if (target <= last) return true;
        break;
    }

    return false;
}

fn collect_span_codes(
    input: *const Plan,
    bounds: Bounds,
    file_covered: []const []const u8,
    out: *[rule_count_max][]const u8,
) u32 {
    assert(bounds.first <= bounds.last);
    assert(bounds.last < input.lines.count());
    assert(file_covered.len <= rule_count_max);

    var count: u32 = 0;

    for (input.diagnostics.slice()) |held| {
        if (is_file_level(held.span)) continue;
        if (std.mem.eql(u8, held.code, input.unnamed)) continue;
        if (code_listed(file_covered, held.code)) continue;

        const target = input.lines.line_of(held.span.offset);
        if (target < bounds.first) continue;
        if (target > bounds.last) break;

        if (!code_listed(out[0..count], held.code)) {
            if (count < rule_count_max) {
                out[count] = held.code;
                count += 1;
            }
        }
    }

    assert(count <= rule_count_max);

    return count;
}

fn append_trailing(input: *const Plan, line: u32, codes: []const []const u8) ?u32 {
    assert(line < input.lines.count());
    assert(codes.len > 0);

    var buffer: [joined_bytes_max]u8 = undefined;
    const joined = codes_joined(&buffer, codes);
    const end = input.lines.line_span(line, input.source).end();
    const gap: []const u8 = if (input.language == .zig) " " else "  ";

    input.fixes.open("Suppress the finding", .safe, line);

    input.fixes.edit_formatted(
        .{ .offset = end, .length = 0 },
        "{s}{s} {s} {s}",
        .{ gap, input.prefix, line_marker, joined },
    ) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
    };

    return input.fixes.close();
}

fn extend_directive(
    input: *const Plan,
    entry: *const Regions.Suppression,
    codes: []const []const u8,
) ?u32 {
    assert(entry.kind == .line or entry.kind == .file);
    assert(codes.len > 0);

    const payload = entry.payload.text(input.source);
    var missing: [rule_count_max][]const u8 = undefined;
    var count: u32 = 0;

    for (codes) |code| {
        if (payload_contains(&.{ .code = code, .payload = payload })) continue;
        if (count >= rule_count_max) break;

        missing[count] = code;
        count += 1;
    }

    if (count == 0) return null;

    var buffer: [joined_bytes_max]u8 = undefined;
    const joined = codes_joined(&buffer, missing[0..count]);
    const directive_line = input.lines.line_of(entry.payload.offset);

    input.fixes.open("Suppress the finding", .safe, directive_line);

    input.fixes.edit_formatted(
        .{ .offset = entry.payload.end(), .length = 0 },
        ", {s}",
        .{joined},
    ) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
    };

    return input.fixes.close();
}

fn insert_own_line(input: *const Plan, line: u32, codes: []const []const u8) ?u32 {
    assert(line < input.lines.count());
    assert(codes.len > 0);

    var joined_buffer: [joined_bytes_max]u8 = undefined;
    const joined = codes_joined(&joined_buffer, codes);
    const span = input.lines.line_span(line, input.source);
    const eol = line_ending_of(input.lines, input.source, line);
    const width: u32 = @intCast(input.prefix.len + 1 + line_marker.len + 1 + joined.len);
    const spaces = safe_indent(span.text(input.source), width);
    var indent_buffer: [own_line_columns_max]u8 = @splat(' ');

    assert(spaces <= own_line_columns_max);

    input.fixes.open("Suppress the finding", .safe, line);

    input.fixes.edit_formatted(
        .{ .offset = span.offset, .length = 0 },
        "{s}{s} {s} {s}{s}",
        .{ indent_buffer[0..spaces], input.prefix, line_marker, joined, eol },
    ) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
    };

    return input.fixes.close();
}

fn wrap_region(input: *const Plan, bounds: Bounds, codes: []const []const u8) ?u32 {
    assert(bounds.first <= bounds.last);
    assert(codes.len > 0);

    var joined_buffer: [joined_bytes_max]u8 = undefined;
    const joined = codes_joined(&joined_buffer, codes);
    const span_first = input.lines.line_span(bounds.first, input.source);
    const span_last = input.lines.line_span(bounds.last, input.source);
    const terminated_last = input.lines.line_span_terminated(bounds.last, input.source);
    const eol = line_ending_of(input.lines, input.source, bounds.first);
    const width: u32 = @intCast(input.prefix.len + 1 + disable.len + 1 + joined.len);
    const spaces = safe_indent(span_first.text(input.source), width);
    var indent_buffer: [own_line_columns_max]u8 = @splat(' ');
    const indent = indent_buffer[0..spaces];
    const lead = if (span_last.end() == terminated_last.end()) eol else "";

    input.fixes.open("Suppress the finding", .safe, bounds.first);

    input.fixes.edit_formatted(
        .{ .offset = span_first.offset, .length = 0 },
        "{s}{s} {s} {s}{s}",
        .{ indent, input.prefix, disable, joined, eol },
    ) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
    };

    input.fixes.edit_formatted(
        .{ .offset = terminated_last.end(), .length = 0 },
        "{s}{s}{s} {s} {s}{s}",
        .{ lead, indent, input.prefix, enable, joined, eol },
    ) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
    };

    return input.fixes.close();
}

fn covering_directive(regions: *const Regions, line: u32) ?Regions.Suppression {
    assert(regions.entries.count() <= regions.entries.capacity());
    assert(line < std.math.maxInt(u32));

    var matched: ?Regions.Suppression = null;

    for (regions.entries.const_slice()) |entry| {
        if (entry.kind != .line) continue;
        if (entry.wildcard) continue;
        if (entry.unclosed) continue;
        if (entry.payload.length == 0) continue;
        if (entry.first > line) continue;
        if (line > entry.line) continue;
        if (entry.trailing) return entry;

        matched = entry;
    }

    return matched;
}

fn line_has_directive(regions: *const Regions, lines: *const LineIndex, line: u32) bool {
    assert(line < lines.count());
    assert(regions.entries.count() <= regions.entries.capacity());

    for (regions.entries.const_slice()) |entry| {
        const line_start = lines.line_of(entry.span.offset);
        const line_end = lines.line_of(entry.span.end() -| 1);

        if (line < line_start) continue;
        if (line <= line_end) return true;
    }

    return false;
}

fn preceded_by_line_directive(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.suppressions.entries.count() <= input.suppressions.entries.capacity());

    if (line == 0) return false;

    const above = line - 1;

    for (input.suppressions.entries.const_slice()) |entry| {
        if (entry.kind != .line) continue;
        if (entry.trailing) continue;
        if (input.lines.line_of(entry.span.end() -| 1) != above) continue;
        if (entry.first > line) continue;
        if (line <= entry.line) return true;
    }

    return false;
}

fn can_append_trailing(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.prefix.len > 0);

    const span = input.lines.line_span(line, input.source);
    const end = span.end();

    if (line == 0) {
        if (std.mem.startsWith(u8, span.text(input.source), "#!")) return false;
    }

    if (line_has_directive(input.suppressions, input.lines, line)) return false;
    if (line_continues_backslash(input.language, input.source, input.tokens, span)) return false;

    if (input.state) |state| {
        if (state.placement_known) {
            if (state.terminator_enclosed(line)) return false;
        }
    }

    if (end < input.source.len) {
        if (byte_inside_raw_token(input.tokens, end)) return false;
    }

    const after = token_at_or_after(input.tokens, end);
    var cursor = after;

    for (0..after) |_| {
        if (cursor == 0) break;

        cursor -= 1;

        const held = input.tokens[cursor];
        if (held.end() < end) break;
        if (held.length == 0) continue;

        if (token_blocks_trailing(input, span, held)) return false;
    }

    return true;
}

fn token_blocks_trailing(input: *const Plan, line_span: Span, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= input.source.len);
    assert(line_span.end() <= input.source.len);

    if (token.kind == .string) {
        if (input.language != .zig) return false;
        return std.mem.startsWith(u8, token.text(input.source), "\\\\");
    }

    if (token.kind != .comment) return false;

    const text = token.text(input.source);
    if (!std.mem.startsWith(u8, text, input.prefix)) return false;

    if (token.offset >= line_span.offset) {
        const before = std.mem.trim(
            u8,
            input.source[line_span.offset..token.offset],
            ascii_whitespace,
        );

        if (before.len == 0) return true;
    }

    if (std.mem.startsWith(u8, text, "///")) return true;
    if (std.mem.startsWith(u8, text, "//!")) return true;
    if (std.mem.find(u8, text, reason_mark) != null) return true;
    return comment_has_directive_word(text);
}

fn can_precede(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.source.len <= std.math.maxInt(u32));

    if (line <= 1) {
        if (cookie_line(input) == 1) return false;
    }

    if (line == 0) {
        const span = input.lines.line_span(line, input.source);

        return !std.mem.startsWith(u8, span.text(input.source), "#!");
    }

    const start = input.lines.line_start(line);

    assert(start > 0);

    if (input.state) |state| {
        if (state.placement_known) {
            if (state.terminator_enclosed(line - 1)) return false;
        }
    }

    if (byte_inside_raw_token(input.tokens, start - 1)) return false;

    const previous = input.lines.line_span(line - 1, input.source);
    return !line_continues_backslash(input.language, input.source, input.tokens, previous);
}

fn comment_run_line(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.prefix.len > 0);

    if (line == 0) {
        const text = input.lines.line_span(0, input.source).text(input.source);
        if (std.mem.startsWith(u8, text, "#!")) return false;
    }

    if (cookie_line(input)) |cookie| {
        if (line == cookie) return false;
    }

    if (line_has_directive(input.suppressions, input.lines, line)) return false;

    if (input.state) |state| {
        if (state.placement_known) {
            if (state.terminator_enclosed(line)) return false;

            if (line > 0) {
                if (state.terminator_enclosed(line - 1)) return false;
            }
        }
    }

    const span = input.lines.line_span(line, input.source);
    const trimmed = std.mem.trimStart(u8, span.text(input.source), ascii_whitespace);
    if (!std.mem.startsWith(u8, trimmed, input.prefix)) return false;
    return !comment_has_directive_word(trimmed);
}

fn comment_run_bounds(input: *const Plan, line: u32) ?Bounds {
    assert(line < input.lines.count());
    assert(input.lines.count() > 0);

    if (!comment_run_line(input, line)) return null;

    const total = input.lines.count();
    var first = line;

    for (0..line) |_| {
        if (first == 0) break;
        if (!comment_run_line(input, first - 1)) break;

        first -= 1;
    }

    var last = line;

    for (0..total - line) |_| {
        if (last + 1 >= total) break;
        if (!comment_run_line(input, last + 1)) break;

        last += 1;
    }

    if (first == last) return null;

    for (0..first) |_| {
        if (first == 0) break;

        if (can_precede(input, first)) {
            if (!preceded_by_line_directive(input, first)) break;
        }

        first -= 1;
    }

    if (!can_precede(input, first)) return null;

    assert(first <= line);
    assert(line <= last);

    return .{ .first = first, .last = last };
}

fn comment_run_needs_wrap(
    input: *const Plan,
    bounds: Bounds,
    options: *const struct { codes: []const []const u8, file_covered: []const []const u8 },
) bool {
    assert(bounds.first < bounds.last);
    assert(bounds.last < input.lines.count());
    assert(options.file_covered.len <= rule_count_max);

    if (code_listed(options.codes, comment_form_code)) return true;

    for (input.diagnostics.slice()) |held| {
        if (is_file_level(held.span)) continue;
        if (code_listed(options.file_covered, held.code)) continue;
        if (!std.mem.eql(u8, held.code, comment_form_code)) continue;

        const target = input.lines.line_of(held.span.offset);

        if (target >= bounds.first) {
            if (target <= bounds.last) return true;
        }
    }

    return false;
}

fn wrap_bounds(input: *const Plan, line: u32) ?Bounds {
    assert(line < input.lines.count());
    assert(input.lines.count() > 0);

    const total = input.lines.count();
    var first = line;

    for (0..line + 1) |_| {
        if (first == 0) break;

        if (can_precede(input, first)) {
            if (!preceded_by_line_directive(input, first)) break;
        }

        first -= 1;
    }

    if (!can_precede(input, first)) return null;

    var last = line;

    for (0..total - line) |_| {
        if (last + 1 >= total) break;
        if (can_precede(input, last + 1)) break;

        last += 1;
    }

    assert(first <= line);
    assert(line <= last);

    return .{ .first = first, .last = last };
}

fn line_continues_backslash(
    language: ?Language,
    source: []const u8,
    tokens: []const Token,
    span: Span,
) bool {
    assert(span.end() <= source.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (language != .python) return false;
    if (span.length == 0) return false;

    const last = span.end() - 1;
    if (source[last] != '\\') return false;

    const index = token_at_or_after(tokens, last);

    if (index < tokens.len) {
        const held = tokens[index];

        if (held.offset <= last) {
            if (last < held.end()) {
                if (held.kind == .comment) return false;
            }
        }
    }

    return true;
}

fn byte_inside_raw_token(tokens: []const Token, offset: u32) bool {
    assert(tokens.len <= std.math.maxInt(u32));
    assert(offset < std.math.maxInt(u32));

    const index = token_at_or_after(tokens, offset);
    if (index >= tokens.len) return false;

    const held = tokens[index];
    if (held.offset > offset) return false;
    return held.kind == .string or held.kind == .comment;
}

fn token_at_or_after(tokens: []const Token, offset: u32) u32 {
    assert(tokens.len <= std.math.maxInt(u32));
    assert(offset < std.math.maxInt(u32));

    var low: u32 = 0;
    var high: u32 = @intCast(tokens.len);

    for (0..search_steps_max) |_| {
        if (low >= high) break;

        const middle = low + (high - low) / 2;

        if (tokens[middle].end() <= offset) {
            low = middle + 1;
        } else {
            high = middle;
        }
    } else unreachable;

    assert(low <= tokens.len);

    return low;
}

fn comment_has_directive_word(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    assert(words.len > 0);

    for (words) |word| {
        if (find_position_ignore_case(0, &.{ .haystack = text, .needle = word }) != null) {
            return true;
        }
    }

    return false;
}

fn code_listed(codes: []const []const u8, code: []const u8) bool {
    assert(code.len > 0);
    assert(codes.len <= rule_count_max);

    for (codes) |held| {
        if (std.mem.eql(u8, held, code)) return true;
    }

    return false;
}

fn payload_contains(options: *const struct { code: []const u8, payload: []const u8 }) bool {
    assert(options.code.len > 0);
    assert(options.payload.len <= std.math.maxInt(u32));

    var parts = std.mem.tokenizeAny(u8, options.payload, ", \t\n\r");

    for (0..options.payload.len + 1) |_| {
        const part = parts.next() orelse return false;
        if (std.mem.eql(u8, part, options.code)) return true;
    }

    unreachable;
}

fn cookie_line(input: *const Plan) ?u32 {
    assert(input.lines.count() > 0);

    if (input.language != .python) return null;

    const declared = scylla.python.encoding.declaration(input.source);
    if (declared.name.length == 0) return null;

    const line = input.lines.line_of(declared.name.offset);

    assert(line <= 1);

    return line;
}

fn codes_joined(buffer: *[joined_bytes_max]u8, codes: []const []const u8) []const u8 {
    assert(codes.len > 0);
    assert(codes.len <= rule_count_max);

    var length: u32 = 0;

    for (codes, 0..) |code, position| {
        const separator: []const u8 = if (position > 0) ", " else "";
        if (length + separator.len + code.len > buffer.len) break;

        @memcpy(buffer[length..][0..separator.len], separator);
        length += @intCast(separator.len);

        @memcpy(buffer[length..][0..code.len], code);
        length += @intCast(code.len);
    }

    assert(length > 0);

    return buffer[0..length];
}

fn line_ending_of(lines: *const LineIndex, source: []const u8, line: u32) []const u8 {
    assert(line < lines.count());
    assert(source.len <= std.math.maxInt(u32));

    const span = lines.line_span(line, source);
    const terminated = lines.line_span_terminated(line, source);
    const ending = source[span.end()..terminated.end()];

    if (ending.len > 0) return ending;

    if (line > 0) {
        const previous = lines.line_span(line - 1, source);
        const terminated_previous = lines.line_span_terminated(line - 1, source);
        const ending_previous = source[previous.end()..terminated_previous.end()];

        if (ending_previous.len > 0) return ending_previous;
    }

    return "\n";
}

fn safe_indent(line_text: []const u8, content_length: u32) u32 {
    assert(line_text.len <= std.math.maxInt(u32));
    assert(content_length > 0);

    var spaces: u32 = 0;

    for (line_text) |byte| {
        if (byte != ' ') break;

        spaces += 1;
    }

    const aligned = spaces - (spaces % indent_columns);

    assert(aligned <= spaces);
    assert(aligned % indent_columns == 0);

    if (aligned + content_length > own_line_columns_max) return 0;
    return aligned;
}

test markers_of {
    const markers = markers_of("//");

    try std.testing.expectEqualStrings("//", markers.annotation);
    try std.testing.expectEqualStrings(line_marker, markers.line);
    try std.testing.expectEqualStrings(file, markers.file);
    try std.testing.expectEqual(@as(usize, 0), markers.open.len);
}

test "a jsx own-line directive targets the next line" {
    const testing = @import("testing.zig");
    const line_too_long = @import("format.zig").line_too_long;

    const source =
        "function View() {\n" ++
        "    return (\n" ++
        "        <div>\n" ++
        "            {/* tigerstyle-ignore: TS012 */}\n" ++
        "            <p>xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx</p>\n" ++
        "        </div>\n" ++
        "    );\n" ++
        "}\n";

    try testing.expect_quiet(line_too_long, .javascript, source);

    var fixture: testing.Fixture = undefined;

    try fixture.init(.javascript, source);
    defer fixture.deinit();

    var comments: scylla.ArrayType(Span) = try .init(std.testing.allocator, 16);
    defer comments.deinit(std.testing.allocator);

    var regions: Regions = try .init(std.testing.allocator, 16);
    defer regions.deinit(std.testing.allocator);

    scan(&regions, &fixture.context, &comments);

    try std.testing.expectEqual(@as(u32, 1), regions.count());

    const entry = regions.entries.get(0);

    try std.testing.expect(!entry.trailing);
    try std.testing.expectEqual(@as(u32, 4), entry.first);
    try std.testing.expectEqual(@as(u32, 4), entry.line);

    const object_source = "const x = {/* tigerstyle-ignore: TS012 */};\n";
    var object_fixture: testing.Fixture = undefined;

    try object_fixture.init(.javascript, object_source);
    defer object_fixture.deinit();

    const start: u32 = @intCast(std.mem.find(u8, object_source, "/*").?);
    const stop: u32 = @intCast(std.mem.find(u8, object_source, "*/").? + 2);
    const span = Span.between(.{ .start = start, .stop = stop });

    try std.testing.expect(jsx_comment_container(&object_fixture.context, span) == null);
}

test "a code list goes on after a comma, and the star of a comment line is no wildcard" {
    const testing = @import("testing.zig");
    const gpa = std.testing.allocator;

    const cases = [_]struct { codes: []const []const u8, comment: []const u8 }{
        .{ .codes = &.{"TS005"}, .comment = "/* tigerstyle-ignore: TS005 */" },
        .{ .codes = &.{"TS005"}, .comment = "/* tigerstyle-ignore: TS005,\n */" },
        .{ .codes = &.{"TS005"}, .comment = "/*\n * tigerstyle-ignore: TS005\n */" },
        .{ .codes = &.{"TS005"}, .comment = "/*\n * tigerstyle-ignore: TS005\n *\n * A.\n */" },
        .{ .codes = &.{"TS005"}, .comment = "/**\n * tigerstyle-ignore: TS005\n * A.\n */" },
        .{ .codes = &.{"TS005"}, .comment = "/*\ntigerstyle-ignore: TS005\nTS037 is on.\n*/" },
        .{ .codes = &.{"TS005"}, .comment = "/*\n * tigerstyle-ignore: TS005,\n *\n * A.\n */" },
        .{ .codes = &.{"TS005"}, .comment = "/*\n * tigerstyle-ignore:\n * TS005\n */" },
        .{
            .codes = &.{ "TS005", "TS037" },
            .comment = "/* tigerstyle-ignore: TS005 TS037 */",
        },
        .{
            .codes = &.{ "TS005", "TS037" },
            .comment = "/*\n * tigerstyle-ignore: TS005,\n * TS037\n */",
        },
        .{
            .codes = &.{ "TS005", "TS037" },
            .comment = "/*\n   tigerstyle-ignore: TS005,\n   TS037\n */",
        },
        .{ .codes = &.{}, .comment = "/* tigerstyle-ignore: * */" },
        .{ .codes = &.{}, .comment = "/*\n * tigerstyle-ignore: *\n * A.\n */" },
        .{ .codes = &.{}, .comment = "/*\n * tigerstyle-ignore: TS005, *\n */" },
        .{ .codes = &.{}, .comment = "/*\n * tigerstyle-ignore:\n * A.\n */" },
    };

    for (cases) |case| {
        for ([_][]const u8{ "\n", "\r\n" }) |line_break| {
            const source = try std.mem.concat(gpa, u8, &.{ case.comment, "\nvar value = 1;\n" });
            defer gpa.free(source);

            const written = try std.mem.replaceOwned(u8, gpa, source, "\n", line_break);
            defer gpa.free(written);

            var fixture: testing.Fixture = undefined;

            try fixture.init(.javascript, written);
            defer fixture.deinit();

            var comments: scylla.ArrayType(Span) = try .init(gpa, 4);
            defer comments.deinit(gpa);

            var regions: Regions = try .init(gpa, 4);
            defer regions.deinit(gpa);

            scan(&regions, &fixture.context, &comments);

            try std.testing.expectEqual(@as(u32, 1), regions.count());

            const entry = regions.entries.get(0);
            const names_every_rule = case.codes.len == 0;

            errdefer std.debug.print("{s}\n", .{written});

            try std.testing.expectEqual(names_every_rule, entry.wildcard);

            for (fixture.context.registry.slice(), 0..) |*rule, index| {
                const is_named = names_every_rule or code_listed(case.codes, rule.code);

                try std.testing.expectEqual(is_named, entry.codes.contains(@intCast(index)));
            }
        }
    }
}

test "directive keywords match in any ascii letter case" {
    const testing = @import("testing.zig");
    const no_lambda = @import("safety.zig").no_lambda;

    const samples = [_][]const u8{
        "# TIGERSTYLE-IGNORE: TS015\ng = lambda v: v\n",
        "# Tigerstyle-Ignore: TS015\ng = lambda v: v\n",
        "# TIGERSTYLE-FILE-IGNORE: TS015\ng = lambda v: v\n",
        "# TIGERSTYLE-DISABLE: TS015\ng = lambda v: v\n# TIGERSTYLE-ENABLE: TS015\n",
    };

    for (samples) |source| {
        try testing.expect_quiet(no_lambda, .python, source);
    }
}
