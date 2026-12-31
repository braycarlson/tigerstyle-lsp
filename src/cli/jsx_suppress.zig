const std = @import("std");
const assert = std.debug.assert;
const jsx = @import("../linter.zig").jsx;
const scylla = @import("scylla");
const ascii_whitespace = scylla.scan.ascii_whitespace;
const Diagnostics = scylla.Diagnostics;
const Fixes = scylla.Fixes;
const Front = scylla.Front;
const JavascriptView = scylla.javascript.View;
const LineIndex = scylla.LineIndex;
const Regions = scylla.suppress.Regions;
const Span = scylla.Span;
const Token = scylla.Token;

pub const Plan = struct {
    diagnostics: *Diagnostics,
    fixes: *Fixes,
    front: *const Front,
    lines: *const LineIndex,
    source: []const u8,
    suppressions: *const Regions,
    tokens: []const Token,
    unnamed: []const u8,
};

const Bounds = struct {
    first: u32,
    last: u32,
};

const FileGroup = struct {
    covered_count: u32,
    unsuppressed: u32,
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

const comment_form_code = "TS031";
const disable = "tigerstyle-disable:";
const enable = "tigerstyle-enable:";
const file = "tigerstyle-file-ignore:";
const indent_columns: u32 = 4;
const joined_bytes_max: u32 = 1_024;
const line_marker = "tigerstyle-ignore:";
const own_line_columns_max: u32 = 80;
const reason_mark = " -- ";
const rule_count_max: u32 = scylla.limits.rule_count_max;
const words = [_][]const u8{ disable, enable, file, line_marker };

pub fn plan(input: *const Plan) u32 {
    assert(input.unnamed.len > 0);
    assert(input.front.language == .javascript or input.front.language == .typescript);
    assert(input.front.node_count() > 0);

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

fn byte_inside_blocking_token(front: *const Front, offset: u32) bool {
    assert(front.node_count() > 0);
    assert(offset < std.math.maxInt(u32));

    const root = front.root_as(JavascriptView);
    const index = jsx.token_at_or_after(root.tokens, offset);
    if (index >= root.tokens.len) return false;

    const held = root.tokens[index];
    if (held.offset > offset) return false;

    assert(index < root.raw.len);

    return switch (root.raw[index]) {
        .comment, .regex, .string, .template_chars, .template_end, .template_start => true,
        else => false,
    };
}

fn plan_file_group(
    input: *const Plan,
    budget: *u32,
    covered: *[rule_count_max][]const u8,
) FileGroup {
    assert(input.unnamed.len > 0);
    assert(input.lines.count() > 0);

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
    const shebang = std.mem.startsWith(
        u8,
        input.lines.line_span(0, input.source).text(input.source),
        "#!",
    );

    const target: u32 = if (shebang) 1 else 0;
    const eol = line_ending_of(input.lines, input.source, 0);

    input.fixes.open("Suppress the finding", .safe, null);

    if (target < input.lines.count()) {
        const offset = input.lines.line_span(target, input.source).offset;

        input.fixes.edit_formatted(
            .{ .offset = offset, .length = 0 },
            "// {s} {s}{s}",
            .{ file, joined, eol },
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
            "{s}// {s} {s}{s}",
            .{ lead, file, joined, eol },
        ) catch |err| switch (err) {
            error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
        };
    }

    return planned_of(.{ .fix_index = input.fixes.close(), .wrapped_last = null });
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

fn append_trailing(input: *const Plan, line: u32, codes: []const []const u8) ?u32 {
    assert(line < input.lines.count());
    assert(codes.len > 0);

    var buffer: [joined_bytes_max]u8 = undefined;
    const joined = codes_joined(&buffer, codes);
    const end = input.lines.line_span(line, input.source).end();

    assert(!jsx.in_children(input.front, end));

    input.fixes.open("Suppress the finding", .safe, line);

    input.fixes.edit_formatted(
        .{ .offset = end, .length = 0 },
        "  // {s} {s}",
        .{ line_marker, joined },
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
    const in_children = jsx.in_children(input.front, span.offset);
    const open: []const u8 = if (in_children) "{/*" else "//";
    const close: []const u8 = if (in_children) " */}" else "";
    const width: u32 = @intCast(open.len + 1 + line_marker.len + 1 + joined.len + close.len);
    const spaces = safe_indent(span.text(input.source), width);
    var indent_buffer: [own_line_columns_max]u8 = @splat(' ');

    assert(spaces <= own_line_columns_max);

    input.fixes.open("Suppress the finding", .safe, line);

    input.fixes.edit_formatted(
        .{ .offset = span.offset, .length = 0 },
        "{s}{s} {s} {s}{s}{s}",
        .{ indent_buffer[0..spaces], open, line_marker, joined, close, eol },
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
    const open_jsx = jsx.in_children(input.front, span_first.offset);
    const close_jsx = jsx.in_children(input.front, terminated_last.end());
    const open_start: []const u8 = if (open_jsx) "{/*" else "//";
    const open_end: []const u8 = if (open_jsx) " */}" else "";
    const close_start: []const u8 = if (close_jsx) "{/*" else "//";
    const close_end: []const u8 = if (close_jsx) " */}" else "";
    const width: u32 = @intCast(open_start.len + 1 + disable.len + 1 + joined.len + open_end.len);
    const spaces = safe_indent(span_first.text(input.source), width);
    var indent_buffer: [own_line_columns_max]u8 = @splat(' ');
    const indent = indent_buffer[0..spaces];
    const lead = if (span_last.end() == terminated_last.end()) eol else "";

    input.fixes.open("Suppress the finding", .safe, bounds.first);

    input.fixes.edit_formatted(
        .{ .offset = span_first.offset, .length = 0 },
        "{s}{s} {s} {s}{s}{s}",
        .{ indent, open_start, disable, joined, open_end, eol },
    ) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {},
    };

    input.fixes.edit_formatted(
        .{ .offset = terminated_last.end(), .length = 0 },
        "{s}{s}{s} {s} {s}{s}{s}",
        .{ lead, indent, close_start, enable, joined, close_end, eol },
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

fn can_append_trailing(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.source.len <= std.math.maxInt(u32));

    const span = input.lines.line_span(line, input.source);
    const end = span.end();

    if (line == 0) {
        if (std.mem.startsWith(u8, span.text(input.source), "#!")) return false;
    }

    if (line_has_directive(input.suppressions, input.lines, line)) return false;
    if (jsx.in_children(input.front, end)) return false;

    if (end < input.source.len) {
        if (byte_inside_blocking_token(input.front, end)) return false;
    }

    const after = jsx.token_at_or_after(input.tokens, end);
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

fn can_precede(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.source.len <= std.math.maxInt(u32));

    if (line == 0) {
        const span = input.lines.line_span(line, input.source);

        return !std.mem.startsWith(u8, span.text(input.source), "#!");
    }

    const start = input.lines.line_start(line);

    assert(start > 0);

    if (jsx.splits_text(input.front, start)) return false;
    return !byte_inside_blocking_token(input.front, start - 1);
}

fn opens_multi_line_with_findings(
    input: *const Plan,
    line: u32,
    file_covered: []const []const u8,
) bool {
    assert(line < input.lines.count());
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

fn comment_run_line(input: *const Plan, line: u32) bool {
    assert(line < input.lines.count());
    assert(input.source.len <= std.math.maxInt(u32));

    if (line == 0) {
        const text = input.lines.line_span(0, input.source).text(input.source);
        if (std.mem.startsWith(u8, text, "#!")) return false;
    }

    if (line_has_directive(input.suppressions, input.lines, line)) return false;

    const span = input.lines.line_span(line, input.source);
    if (jsx.in_children(input.front, span.offset)) return false;

    const trimmed = std.mem.trimStart(u8, span.text(input.source), ascii_whitespace);
    if (!std.mem.startsWith(u8, trimmed, "//")) return false;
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

fn token_blocks_trailing(input: *const Plan, line_span: Span, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= input.source.len);
    assert(line_span.end() <= input.source.len);

    if (token.kind != .comment) return false;

    const text = token.text(input.source);
    if (!std.mem.startsWith(u8, text, "//")) return false;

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

fn planned_of(options: struct { fix_index: ?u32, wrapped_last: ?u32 }) Planned {
    assert(options.fix_index != std.math.maxInt(u32));
    assert(options.wrapped_last != std.math.maxInt(u32));

    const held = options.fix_index orelse return .unplaced;

    return .{ .placed = .{ .fix = held, .wrapped_last = options.wrapped_last } };
}

fn is_file_level(span: Span) bool {
    assert(span.length <= std.math.maxInt(u32) - span.offset);

    return span.offset == 0 and span.length == 0;
}

fn code_listed(codes: []const []const u8, wanted: []const u8) bool {
    assert(wanted.len > 0);
    assert(codes.len <= rule_count_max);

    for (codes) |code| {
        if (std.mem.eql(u8, code, wanted)) return true;
    }

    return false;
}

fn comment_has_directive_word(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    for (words) |word| {
        if (std.mem.find(u8, text, word) != null) return true;
    }

    return false;
}

fn payload_contains(options: *const struct { code: []const u8, payload: []const u8 }) bool {
    assert(options.code.len > 0);
    assert(options.payload.len <= std.math.maxInt(u32));

    var parts = std.mem.splitScalar(u8, options.payload, ',');

    for (0..options.payload.len + 1) |_| {
        const part = parts.next() orelse break;
        const trimmed = std.mem.trim(u8, part, ascii_whitespace);

        if (std.mem.eql(u8, trimmed, options.code)) return true;
    }

    return false;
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
