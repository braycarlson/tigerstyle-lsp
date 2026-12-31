const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Category = scylla.View.Category;
const Front = scylla.Front;
const Index = scylla.LineIndex;
const Language = scylla.Language;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const View = scylla.View;

calls_ordered: bool,
enclosing: []u32,
ends: []u32,
firsts: []u32,
limits: []u32,
ordered: [category_count]bool,
ranges: [category_count]Range,
starts: []u32,

const Enclosures = @This();

pub const Outward = struct {
    enclosures: *const Enclosures,
    entry: u32,
    offset: u32,
    ordered: bool,
    positions: []const u32,
    range: Range,
    remaining: u32,

    pub fn next(walk: *Outward) ?u32 {
        assert(walk.positions.len == walk.range.count);

        for (0..walk.remaining) |_| {
            const entry = walk.entry;
            if (entry == entry_none) return null;

            assert(entry >= walk.range.base);

            walk.entry = walk.outside_of(entry);
            walk.remaining -= 1;

            const position = walk.positions[entry - walk.range.base];
            if (!walk.ordered) return position;
            if (walk.offset < walk.enclosures.limits[entry]) return position;
        }

        return null;
    }

    fn outside_of(walk: *const Outward, entry: u32) u32 {
        assert(entry >= walk.range.base);
        assert(entry < walk.range.base + walk.range.count);

        if (walk.ordered) return walk.enclosures.enclosing[entry];
        if (entry == walk.range.base) return entry_none;
        return entry - 1;
    }
};

const Innermost = union(enum) {
    absent,
    found: u32,
    unordered,
};

const Range = struct {
    base: u32,
    count: u32,
};

const categories = [_]Category{
    .block,
    .branch,
    .except,
    .function,
    .lambda,
    .loop,
    .match,
    .parameters,
    .@"struct",
    .@"try",
};

const category_count = categories.len;
const entry_none: u32 = std.math.maxInt(u32);

comptime {
    assert(category_count == 10);
}

pub fn init(gpa: std.mem.Allocator, entry_count_max: u32) std.mem.Allocator.Error!Enclosures {
    assert(entry_count_max > 0);
    assert(entry_count_max < entry_none);

    const enclosing = try StaticAllocator.reserve(u32, gpa, entry_count_max);
    errdefer StaticAllocator.release(u32, gpa, enclosing);

    const ends = try StaticAllocator.reserve(u32, gpa, entry_count_max);
    errdefer StaticAllocator.release(u32, gpa, ends);

    const firsts = try StaticAllocator.reserve(u32, gpa, entry_count_max);
    errdefer StaticAllocator.release(u32, gpa, firsts);

    const limits = try StaticAllocator.reserve(u32, gpa, entry_count_max);
    errdefer StaticAllocator.release(u32, gpa, limits);

    const starts = try StaticAllocator.reserve(u32, gpa, entry_count_max);

    return .{
        .calls_ordered = false,
        .enclosing = enclosing,
        .ends = ends,
        .firsts = firsts,
        .limits = limits,
        .ordered = @splat(false),
        .ranges = @splat(.{ .base = 0, .count = 0 }),
        .starts = starts,
    };
}

pub fn deinit(enclosures: *Enclosures, gpa: std.mem.Allocator) void {
    assert(enclosures.starts.len == enclosures.limits.len);
    assert(enclosures.starts.len == enclosures.ends.len);

    StaticAllocator.release(u32, gpa, enclosures.enclosing);
    StaticAllocator.release(u32, gpa, enclosures.ends);
    StaticAllocator.release(u32, gpa, enclosures.firsts);
    StaticAllocator.release(u32, gpa, enclosures.limits);
    StaticAllocator.release(u32, gpa, enclosures.starts);
    enclosures.* = undefined;
}

pub fn build(
    enclosures: *Enclosures,
    front: *const Front,
    lines: *const Index,
    source: []const u8,
) void {
    assert(source.len <= std.math.maxInt(u32));

    var base: u32 = 0;

    for (categories, 0..) |category, slot| {
        const count: u32 = @intCast(front.nodes_of(category).len);

        assert(base + count <= enclosures.starts.len);

        enclosures.ranges[slot] = .{ .base = base, .count = count };
        enclosures.ordered[slot] = enclosures.category_build(front, lines, source, slot);
        base += count;
    }

    enclosures.calls_ordered = offsets_ascend(front, .call);

    assert(base <= front.node_count());

    enclosures.branches_build(front);
}

pub fn branch_first(enclosures: *const Enclosures, front: *const Front, branch: View) View {
    assert(branch.category() == .branch);

    const ordinal = ordinal_of(front, branch);
    const first = front.view(enclosures.firsts[ordinal]).?;

    assert(first.category() == .branch);
    assert(first.index() <= branch.index());

    return first;
}

fn branches_build(enclosures: *Enclosures, front: *const Front) void {
    const positions = front.nodes_of(.branch);

    assert(positions.len <= enclosures.firsts.len);

    for (positions, 0..) |position, ordinal| {
        const before = branch_before(front.view(position).?);

        const first = if (before) |branch|
            enclosures.firsts[ordinal_of(front, branch)]
        else
            position;

        assert(first <= position);

        enclosures.firsts[ordinal] = first;
    }
}

fn branch_before(branch: View) ?View {
    assert(branch.category() == .branch);

    const above = branch.parent() orelse return null;

    const before: View = switch (branch) {
        .go => above,
        .javascript => |held| before: {
            if (held.kind() != .if_statement) return null;
            if (above.javascript.kind() != .else_clause) return null;

            break :before above.parent() orelse return null;
        },
        .python => |held| before: {
            if (held.kind() != .@"if") return null;
            if (above.python.kind() != .else_clause) return null;

            break :before above.parent() orelse return null;
        },
        .zig => |held| before: {
            if (held.kind() != .@"if") return null;
            if (above.zig.kind() != .@"if") return null;
            if (above.child_first().?.index() == branch.index()) return null;

            break :before above;
        },
        .odin, .rust => return null,
    };

    return if (before.category() == .branch) before else null;
}

fn ordinal_of(front: *const Front, branch: View) u32 {
    assert(branch.category() == .branch);

    const positions = front.nodes_of(.branch);
    const after = std.sort.partitionPoint(u32, positions, branch.index(), is_at_or_before);

    assert(after > 0);
    assert(positions[after - 1] == branch.index());

    return @intCast(after - 1);
}

fn category_build(
    enclosures: *Enclosures,
    front: *const Front,
    lines: *const Index,
    source: []const u8,
    slot: usize,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(slot < enclosures.ranges.len);

    const range = enclosures.ranges[slot];
    const positions = front.nodes_of(categories[slot]);

    assert(positions.len == range.count);

    for (positions, 0..) |position, ordinal| {
        const entry = range.base + @as(u32, @intCast(ordinal));
        const view = front.view(position) orelse return false;
        const span = view.span();

        if (ordinal > 0) {
            if (span.offset < enclosures.starts[entry - 1]) return false;
        }

        enclosures.starts[entry] = span.offset;
        enclosures.ends[entry] = span.end();
        enclosures.limits[entry] = limit_of(front.language, lines, source, span);

        enclosures.enclosing[entry] = enclosures.enclosing_of(.{
            .base = range.base,
            .entry = entry,
        });
    }

    return true;
}

fn offsets_ascend(front: *const Front, category: Category) bool {
    assert(category != .other);

    const positions = front.nodes_of(category);
    var previous: u32 = 0;

    assert(positions.len <= front.node_count());

    for (positions) |position| {
        const view = front.view(position) orelse return false;
        const offset = view.span().offset;
        if (offset < previous) return false;

        previous = offset;
    }

    return true;
}

fn enclosing_of(enclosures: *const Enclosures, options: struct { base: u32, entry: u32 }) u32 {
    assert(options.entry >= options.base);

    const start = enclosures.starts[options.entry];
    var candidate = if (options.entry == options.base) entry_none else options.entry - 1;

    for (0..options.entry - options.base + 1) |_| {
        if (candidate == entry_none) return entry_none;

        assert(candidate >= options.base);
        assert(candidate < options.entry);

        if (enclosures.reach_of(candidate) > start) return candidate;

        candidate = enclosures.enclosing[candidate];
    }

    unreachable;
}

pub fn limit_of(language: Language, lines: *const Index, source: []const u8, span: Span) u32 {
    assert(span.end() <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    if (language != .python) return span.end();

    const line = lines.line_of(span.end() -| 1);

    return lines.line_span(line, source).end();
}

fn reach_of(enclosures: *const Enclosures, entry: u32) u32 {
    assert(entry < enclosures.limits.len);

    return @max(enclosures.limits[entry], enclosures.ends[entry]);
}

pub fn slot_of(category: Category) ?u32 {
    for (categories, 0..) |held, slot| {
        if (held == category) return @intCast(slot);
    }

    return null;
}

pub fn outward(
    enclosures: *const Enclosures,
    front: *const Front,
    options: struct { offset: u32, slot: u32 },
) Outward {
    assert(options.slot < category_count);

    const ordered = enclosures.ordered[options.slot];
    const range = enclosures.ranges[options.slot];
    const positions = front.nodes_of(categories[options.slot]);

    assert(positions.len == range.count);

    const entry = entry: {
        if (ordered) {
            break :entry enclosures.entry_at_or_before(range, options.offset) orelse entry_none;
        }

        break :entry if (range.count == 0) entry_none else range.base + range.count - 1;
    };

    return .{
        .enclosures = enclosures,
        .entry = entry,
        .offset = options.offset,
        .ordered = ordered,
        .positions = positions,
        .range = range,
        .remaining = range.count,
    };
}

pub fn innermost(
    enclosures: *const Enclosures,
    front: *const Front,
    options: struct { offset: u32, slot: u32 },
) Innermost {
    assert(options.slot < category_count);

    if (!enclosures.ordered[options.slot]) return .unordered;

    const range = enclosures.ranges[options.slot];
    const positions = front.nodes_of(categories[options.slot]);
    var entry = enclosures.entry_at_or_before(range, options.offset) orelse return .absent;

    assert(positions.len == range.count);

    for (0..range.count) |_| {
        assert(enclosures.starts[entry] <= options.offset);

        if (options.offset < enclosures.ends[entry]) return .{
            .found = positions[entry - range.base],
        };

        entry = enclosures.enclosing[entry];

        if (entry == entry_none) return .absent;
    }

    unreachable;
}

fn entry_at_or_before(enclosures: *const Enclosures, range: Range, offset: u32) ?u32 {
    assert(range.base + range.count <= enclosures.starts.len);

    const starts = enclosures.starts[range.base..][0..range.count];
    const after = std.sort.partitionPoint(u32, starts, offset, is_at_or_before);

    assert(after <= starts.len);

    if (after == 0) return null;

    const entry = range.base + @as(u32, @intCast(after - 1));

    assert(entry < range.base + range.count);

    return entry;
}

fn is_at_or_before(limit: u32, position: u32) bool {
    return position <= limit;
}
