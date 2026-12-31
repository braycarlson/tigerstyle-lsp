const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("../context.zig");
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const scan = scylla.scan;

pub const Entry = struct {
    is_assigned: bool,
    range: TokenRange,
};

pub const Place = struct {
    is_a_type: bool,
    macro: ?u32,
    range: TokenRange,
    steps: Steps,

    pub fn at(place: *const Place, range: TokenRange) Place {
        assert(range.start <= range.end);
        assert(place.steps.count <= step_count_max);

        return .{
            .is_a_type = place.is_a_type,
            .macro = place.macro,
            .range = range,
            .steps = place.steps,
        };
    }

    pub fn of_type(range: TokenRange) Place {
        assert(range.start <= range.end);

        return .{ .is_a_type = true, .macro = null, .range = range, .steps = .empty };
    }

    pub fn of_value(range: TokenRange) Place {
        assert(range.start <= range.end);

        return .{ .is_a_type = false, .macro = null, .range = range, .steps = .empty };
    }

    pub fn stepped(place: *const Place, step: *const Step) Place {
        assert(place.range.start <= place.range.end);
        assert(place.steps.count <= step_count_max);

        var held = place.*;

        held.steps.push(step);

        return held;
    }
};

pub const Source = union(enum) {
    absent,
    any,
    place: Place,
};

pub const Step = union(enum) {
    element,
    iterated: u32,
    key: []const u8,
    pointee,
    position: u32,
    result,
    unknown,

    pub fn equals(step: *const Step, other: *const Step) bool {
        const is_same_kind = std.meta.activeTag(step.*) == std.meta.activeTag(other.*);

        return switch (step.*) {
            .element, .pointee, .result, .unknown => is_same_kind,
            .iterated => |position| other.* == .iterated and position == other.iterated,
            .key => |key| other.* == .key and std.mem.eql(u8, key, other.key),
            .position => |position| other.* == .position and position == other.position,
        };
    }
};

pub const Steps = struct {
    count: u32,
    held: [step_count_max]Step,

    pub const empty: Steps = .{ .count = 0, .held = @splat(.unknown) };

    pub fn equals(steps: *const Steps, other: *const Steps) bool {
        assert(steps.count <= step_count_max);
        assert(other.count <= step_count_max);

        if (steps.count != other.count) return false;

        for (steps.held[0..steps.count], other.held[0..other.count]) |step, expected| {
            if (!step.equals(&expected)) return false;
        }

        return true;
    }

    pub fn joined(options: struct { later: *const Steps, steps: *const Steps }) Steps {
        assert(options.steps.count <= step_count_max);
        assert(options.later.count <= step_count_max);

        var held = options.steps.*;

        for (options.later.held[0..options.later.count]) |step| held.push(&step);

        return held;
    }

    pub fn last(steps: *const Steps) ?Step {
        assert(steps.count <= step_count_max);

        if (steps.count == 0) return null;
        return steps.held[steps.count - 1];
    }

    pub fn one(step: *const Step) Steps {
        var held: Steps = .empty;

        held.push(step);

        assert(held.count == 1);
        assert(held.held[0].equals(step));

        return held;
    }

    pub fn popped(steps: *const Steps) Steps {
        assert(steps.count > 0);
        assert(steps.count <= step_count_max);

        var held = steps.*;

        held.count -= 1;
        held.held[held.count] = .unknown;

        return held;
    }

    pub fn push(steps: *Steps, step: *const Step) void {
        assert(steps.count <= step_count_max);

        if (steps.count == step_count_max) {
            steps.held[step_count_max - 1] = .unknown;

            return;
        }

        steps.held[steps.count] = step.*;
        steps.count += 1;
    }
};

const item_count_max: u32 = 64;
const item_token_count_max: u32 = 256;
const key_token_count_max: u32 = 4096;
const optional_marks = [_][]const u8{ "!", "?" };
const spread_marks = [_][]const u8{ "*", "**", "..", "..." };
const step_count_max: u32 = 8;

pub fn grouped_in(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (!context.tokens[range.start].opens_a_group_or_block()) return null;

    const close = context.pairs.partner_of(range.start) orelse return null;
    if (close + 1 != range.end) return null;
    return .{ .end = close, .start = range.start + 1 };
}

pub fn keyed_in(context: *const Context, group: TokenRange, wanted: []const u8) ?Entry {
    assert(group.start <= group.end);
    assert(group.end <= context.tokens.len);
    assert(wanted.len > 0);

    var cursor = group.start;

    for (0..key_token_count_max) |_| {
        if (cursor >= group.end) return null;

        const token = context.tokens[cursor];
        const names = token.kind == .identifier or token.kind == .keyword;

        if (names) {
            if (std.mem.eql(u8, context.text(token), wanted)) {
                if (entry_after(context, cursor, group)) |entry| return entry;
            }
        }

        cursor = past_group(context, cursor);
    }

    return null;
}

pub fn nth_in(context: *const Context, range: TokenRange, position: u32) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (position >= item_count_max) return null;

    var cursor = range.start;

    for (0..position + 1) |ordinal| {
        if (cursor >= range.end) return null;

        const end = item_end(context, .{ .end = range.end, .start = cursor });
        const item = trimmed(context, .{ .end = end, .start = cursor });
        if (item.start >= item.end) return null;

        const text = context.text(context.tokens[item.start]);
        if (scan.word_in(&spread_marks, text)) return null;
        if (ordinal == position) return item;

        cursor = @min(end + 1, range.end);
    }

    return null;
}

pub fn past_group(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (!context.tokens[index].opens_a_group_or_block()) return index + 1;

    const partner = context.pairs.partner_of(index) orelse return index + 1;

    assert(partner > index);

    return partner + 1;
}

pub fn past_names(context: *const Context, bounds: struct { end: u32, name: u32 }) ?u32 {
    assert(bounds.name < bounds.end);
    assert(bounds.end <= context.tokens.len);

    var cursor = bounds.name;

    for (0..item_count_max) |_| {
        const mark = context.significant_after(cursor) orelse return null;
        if (mark >= bounds.end) return null;
        if (!context.tokens[mark].is_punctuation(.comma)) return mark;

        const sibling = context.significant_after(mark) orelse return null;
        if (sibling >= bounds.end) return null;

        cursor = sibling;
    }

    return null;
}

pub fn position_among(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;
    var position: u32 = 0;

    for (0..item_token_count_max) |_| {
        if (cursor >= range.end) return position;
        if (context.tokens[cursor].is_punctuation(.comma)) position += 1;

        cursor = past_group(context, cursor);
    }

    return null;
}

pub fn signed_in(context: *const Context, group: TokenRange) ?TokenRange {
    assert(group.start <= group.end);
    assert(group.end <= context.tokens.len);

    if (context.front.language != .typescript) return null;

    var cursor = group.start;

    for (0..item_count_max) |_| {
        if (cursor >= group.end) return null;

        const item: TokenRange = .{
            .end = item_end(context, .{ .end = group.end, .start = cursor }),
            .start = cursor,
        };

        if (signature_type(context, trimmed(context, item))) |typed| return typed;

        cursor = @min(item.end + 1, group.end);
    }

    return null;
}

pub fn trimmed(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var held = range;

    for (range.start..range.end) |_| {
        if (Token.is_significant(context.tokens[held.start].kind)) break;

        held.start += 1;
    }

    for (held.start..range.end) |_| {
        if (Token.is_significant(context.tokens[held.end - 1].kind)) break;

        held.end -= 1;
    }

    return held;
}

fn embeds_a_type(context: *const Context, bounds: struct { end: u32, key: u32 }) bool {
    assert(bounds.key < bounds.end);
    assert(context.front.language == .go);

    if (bounds.key + 1 >= bounds.end) return true;

    const next = context.tokens[bounds.key + 1];
    if (next.is_punctuation(.semicolon)) return true;

    return switch (next.kind) {
        .comment, .newline, .string => true,
        else => false,
    };
}

fn entry_after(context: *const Context, key: u32, group: TokenRange) ?Entry {
    assert(group.start <= key);
    assert(key < group.end);

    const lists_names = context.front.language == .go or context.front.language == .odin;

    const listed = if (lists_names)
        past_names(context, .{ .end = group.end, .name = key })
    else
        null;

    const after = listed orelse @min(context.significant_after(key) orelse group.end, group.end);

    if (context.front.language == .go) {
        const follows_a_name = key > group.start and
            context.tokens[key - 1].kind == .identifier;

        if (follows_a_name) return null;

        if (embeds_a_type(context, .{ .end = group.end, .key = key })) return .{
            .is_assigned = false,
            .range = .{ .end = key + 1, .start = key },
        };

        if (after >= group.end) return null;
        if (context.tokens[after].is_punctuation(.colon)) return entry_from(context, after, group);

        const line: TokenRange = .{ .end = group.end, .start = after };

        return .{
            .is_assigned = false,
            .range = .{ .end = line_end(context, line), .start = after },
        };
    }

    const stands_alone = after >= group.end or context.tokens[after].is_punctuation(.comma);
    if (stands_alone) return .{
        .is_assigned = true,
        .range = .{ .end = key + 1, .start = key },
    };

    const text = context.text(context.tokens[after]);
    const mark = if (scan.word_in(&optional_marks, text)) after + 1 else after;
    if (mark >= group.end) return null;
    return entry_from(context, mark, group);
}

fn entry_from(context: *const Context, mark: u32, group: TokenRange) ?Entry {
    assert(group.start < mark);
    assert(mark < group.end);

    const token = context.tokens[mark];
    const is_assigned = token.is_punctuation(.assign);

    if (!is_assigned) {
        if (!token.is_punctuation(.colon)) return null;
        if (context.is_path_separator(token)) return null;
    }

    const rest: TokenRange = .{ .end = group.end, .start = mark + 1 };

    return .{
        .is_assigned = is_assigned,
        .range = .{ .end = item_end(context, rest), .start = rest.start },
    };
}

fn item_end(context: *const Context, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var angles: u32 = 0;
    var cursor = range.start;

    for (0..item_token_count_max) |_| {
        if (cursor >= range.end) return range.end;

        const token = context.tokens[cursor];

        if (angles == 0) {
            if (token.is_punctuation(.comma)) return cursor;
        }

        if (token.is_punctuation(.semicolon)) return cursor;

        if (nests_in_angles(context)) {
            const text = context.text(token);
            if (std.mem.eql(u8, text, "<")) angles += 1;
            if (std.mem.eql(u8, text, ">")) angles -|= 1;
            if (std.mem.eql(u8, text, ">>")) angles -|= 2;
        }

        cursor = past_group(context, cursor);
    }

    return @min(cursor, range.end);
}

fn line_end(context: *const Context, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..item_token_count_max) |_| {
        if (cursor >= range.end) return range.end;
        if (context.tokens[cursor].kind == .newline) return cursor;
        if (context.tokens[cursor].is_punctuation(.semicolon)) return cursor;

        cursor = past_group(context, cursor);
    }

    return @min(cursor, range.end);
}

fn nests_in_angles(context: *const Context) bool {
    return switch (context.front.language) {
        .rust, .typescript => true,
        .css, .go, .javascript, .markup, .odin, .python, .zig => false,
    };
}

fn signature_type(context: *const Context, item: TokenRange) ?TokenRange {
    assert(item.start <= item.end);
    assert(context.front.language == .typescript);

    if (item.start >= item.end) return null;

    const is_readonly = std.mem.eql(u8, context.text(context.tokens[item.start]), "readonly");
    const open = if (is_readonly) item.start + 1 else item.start;
    if (open >= item.end) return null;
    if (!context.tokens[open].is_punctuation(.bracket_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close + 2 >= item.end) return null;
    if (!context.tokens[close + 1].is_punctuation(.colon)) return null;
    return .{ .end = item.end, .start = close + 2 };
}
