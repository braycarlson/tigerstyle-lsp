const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;

count: u32,
spans: []Span,

const FailureSpans = @This();

pub fn init(gpa: std.mem.Allocator, span_count_max: u32) std.mem.Allocator.Error!FailureSpans {
    assert(span_count_max > 0);

    const spans = try StaticAllocator.reserve(Span, gpa, span_count_max);

    assert(spans.len == span_count_max);

    return .{ .count = 0, .spans = spans };
}

pub fn deinit(failures: *FailureSpans, gpa: std.mem.Allocator) void {
    assert(failures.count <= failures.spans.len);

    StaticAllocator.release(Span, gpa, failures.spans);
    failures.* = undefined;
}

pub fn clear(failures: *FailureSpans) void {
    failures.count = 0;

    assert(failures.spans.len > 0);
}

pub fn contains(failures: *const FailureSpans, offset: u32) bool {
    assert(failures.count <= failures.spans.len);
    assert(offset < std.math.maxInt(u32));

    const held = failures.spans[0..failures.count];
    const after = std.sort.partitionPoint(Span, held, offset, starts_by);

    if (after == 0) return false;
    return held[after - 1].contains(offset);
}

pub fn push(failures: *FailureSpans, span: Span) void {
    assert(failures.count < failures.spans.len);
    assert(span.length > 0);

    if (failures.count > 0) {
        const newest = failures.spans[failures.count - 1];

        assert(newest.offset <= span.offset);

        if (span.end() <= newest.end()) return;

        assert(newest.end() <= span.offset);
    }

    failures.spans[failures.count] = span;
    failures.count += 1;
}

fn starts_by(offset: u32, span: Span) bool {
    assert(span.length > 0);

    return span.offset <= offset;
}

test "an offset is in a failure when one of the spans holds it" {
    var failures: FailureSpans = try .init(std.testing.allocator, 4);
    defer failures.deinit(std.testing.allocator);

    failures.push(.{ .length = 4, .offset = 2 });
    failures.push(.{ .length = 2, .offset = 3 });
    failures.push(.{ .length = 1, .offset = 6 });
    failures.push(.{ .length = 3, .offset = 9 });

    try std.testing.expectEqual(3, failures.count);

    for (0..14) |position| {
        const wanted = switch (position) {
            2...6, 9...11 => true,
            else => false,
        };

        try std.testing.expectEqual(wanted, failures.contains(@intCast(position)));
    }

    failures.clear();

    try std.testing.expect(!failures.contains(2));
}
