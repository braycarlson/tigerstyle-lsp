const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Capacity = scylla.Front.Capacity.Semantic;
const Front = scylla.Front;
const Rules = scylla.python.semantic.Rules;
const Semantic = scylla.python.Semantic;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;

front: ?*const Front,
newest: []u32,
spans: []Span,
starts: []u32,

const NameMentions = @This();

const Role = enum {
    declaration,
    use,
};

const Row = struct {
    slot: u32,
    span: Span,
};

const Rows = struct {
    binding: u32,
    mentions: *const NameMentions,
    reference: u32,
    semantic: *const Semantic,

    fn next(rows: *Rows) ?Row {
        const semantic = rows.semantic;

        assert(rows.binding <= semantic.count());

        if (rows.binding < semantic.count()) {
            const held = semantic.at(rows.binding);
            const role: Role = if (Rules.class_of(held.kind) == .local) .use else .declaration;
            const slot = rows.mentions.slot_of(rows.binding, role);

            rows.binding += 1;

            return .{ .slot = slot, .span = held.name };
        }

        for (rows.reference..semantic.reference_count()) |_| {
            const held = semantic.reference_at(rows.reference);

            rows.reference += 1;

            const binding = switch (held.resolution) {
                .bound => |bound| bound,
                .builtin, .external, .maybe, .unresolved => continue,
            };

            return .{ .slot = rows.mentions.slot_of(binding, .use), .span = held.name };
        }

        assert(rows.reference == semantic.reference_count());

        return null;
    }

    fn of(mentions: *const NameMentions, semantic: *const Semantic) Rows {
        assert(semantic.count() <= mentions.newest.len);
        assert(semantic.count() + semantic.reference_count() <= mentions.spans.len);

        return .{ .binding = 0, .mentions = mentions, .reference = 0, .semantic = semantic };
    }
};

const absent: u32 = std.math.maxInt(u32);
const role_count: u32 = std.enums.values(Role).len;

pub fn init(
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!NameMentions {
    assert(capacity.binding_count_max > 0);
    assert(capacity.reference_count_max > 0);

    const slot_count_max = capacity.binding_count_max * role_count;
    const span_count_max = capacity.binding_count_max + capacity.reference_count_max;
    const newest = try StaticAllocator.reserve(u32, gpa, capacity.binding_count_max);
    errdefer StaticAllocator.release(u32, gpa, newest);

    const spans = try StaticAllocator.reserve(Span, gpa, span_count_max);
    errdefer StaticAllocator.release(Span, gpa, spans);

    return .{
        .front = null,
        .newest = newest,
        .spans = spans,
        .starts = try StaticAllocator.reserve(u32, gpa, slot_count_max + 2),
    };
}

pub fn deinit(mentions: *NameMentions, gpa: std.mem.Allocator) void {
    assert(mentions.newest.len > 0);
    assert(mentions.newest.len * role_count + 2 == mentions.starts.len);

    StaticAllocator.release(u32, gpa, mentions.starts);
    StaticAllocator.release(Span, gpa, mentions.spans);
    StaticAllocator.release(u32, gpa, mentions.newest);
    mentions.* = undefined;
}

pub fn reset(mentions: *NameMentions) void {
    mentions.front = null;

    assert(mentions.newest.len > 0);
}

pub fn ensure(mentions: *NameMentions, front: *const Front) void {
    const semantic = front.bindings().python;

    assert(front.language == .python);
    assert(semantic.count() <= mentions.newest.len);

    if (mentions.front) |held| {
        assert(held == front);

        return;
    }

    mentions.newest_collect(semantic);
    mentions.spans_collect(semantic);
    mentions.spans_sort(semantic.count() * role_count);
    mentions.front = front;
}

fn newest_collect(mentions: *NameMentions, semantic: *const Semantic) void {
    assert(mentions.front == null);
    assert(semantic.count() <= mentions.newest.len);

    const newest = mentions.newest[0..semantic.count()];

    for (newest, 0..) |*held, index| held.* = @intCast(index);

    for (0..newest.len) |behind| {
        const index: u32 = @intCast(newest.len - 1 - behind);
        const previous = semantic.at(index).name_previous;
        if (previous == absent) continue;

        assert(previous < index);

        newest[previous] = newest[index];
    }
}

fn spans_collect(mentions: *NameMentions, semantic: *const Semantic) void {
    assert(mentions.front == null);
    assert(semantic.count() * role_count + 2 <= mentions.starts.len);

    const row_count_max = semantic.count() + semantic.reference_count();
    const starts = mentions.starts[0 .. semantic.count() * role_count + 2];
    var before: u32 = 0;
    var counted: Rows = .of(mentions, semantic);
    var filled: Rows = .of(mentions, semantic);

    @memset(starts, 0);

    for (0..row_count_max) |_| {
        const row = counted.next() orelse break;

        starts[row.slot + 2] += 1;
    }

    for (starts) |*start| {
        before += start.*;
        start.* = before;
    }

    for (0..row_count_max) |_| {
        const row = filled.next() orelse break;
        const start = &starts[row.slot + 1];

        mentions.spans[start.*] = row.span;
        start.* += 1;
    }

    assert(before <= row_count_max);
}

fn spans_sort(mentions: *NameMentions, slot_count: u32) void {
    assert(mentions.front == null);
    assert(slot_count + 2 <= mentions.starts.len);

    for (mentions.starts[0..slot_count], mentions.starts[1 .. slot_count + 1]) |first, after| {
        const spans = mentions.spans[first..after];
        if (std.sort.isSorted(Span, spans, {}, opens_before)) continue;

        std.sort.pdq(Span, spans, {}, opens_before);
    }
}

pub fn is_named_in(mentions: *const NameMentions, binding: u32, range: Span) bool {
    assert(mentions.front != null);
    assert(binding < mentions.front.?.bindings().count());
    assert(range.end() <= mentions.front.?.source.len);

    if (mentions.within(range, mentions.slot_of(binding, .use)).len > 0) return true;
    return mentions.within(range, mentions.slot_of(binding, .declaration)).len > 0;
}

pub fn use_first(mentions: *const NameMentions, binding: u32, range: Span) ?Span {
    assert(mentions.front != null);
    assert(binding < mentions.front.?.bindings().count());
    assert(range.end() <= mentions.front.?.source.len);

    const spans = mentions.within(range, mentions.slot_of(binding, .use));

    return if (spans.len == 0) null else spans[0];
}

pub fn use_last(mentions: *const NameMentions, binding: u32, range: Span) ?Span {
    assert(mentions.front != null);
    assert(binding < mentions.front.?.bindings().count());
    assert(range.end() <= mentions.front.?.source.len);

    const spans = mentions.within(range, mentions.slot_of(binding, .use));

    return if (spans.len == 0) null else spans[spans.len - 1];
}

fn slot_of(mentions: *const NameMentions, binding: u32, role: Role) u32 {
    assert(binding < mentions.newest.len);

    const newest = mentions.newest[binding];

    assert(newest >= binding);

    return switch (role) {
        .declaration => newest * role_count,
        .use => newest * role_count + 1,
    };
}

fn within(mentions: *const NameMentions, range: Span, slot: u32) []const Span {
    assert(range.offset <= range.end());
    assert(slot + 1 < mentions.starts.len);

    const spans = mentions.spans[mentions.starts[slot]..mentions.starts[slot + 1]];
    const first = std.sort.partitionPoint(Span, spans, range.offset, starts_before);
    const after = std.sort.partitionPoint(Span, spans, range.end(), ends_by);

    return if (first < after) spans[first..after] else &.{};
}

fn ends_by(limit: u32, span: Span) bool {
    assert(span.length > 0);

    return span.end() <= limit;
}

fn opens_before(context: void, left: Span, right: Span) bool {
    _ = context;

    return left.offset < right.offset;
}

fn starts_before(offset: u32, span: Span) bool {
    assert(span.length > 0);

    return span.offset < offset;
}
