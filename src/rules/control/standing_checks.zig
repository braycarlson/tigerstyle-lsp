const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const StaticAllocator = scylla.StaticAllocator;

checks: []Check,
count: u32,

const StandingChecks = @This();

pub const Check = struct {
    asleep_until: u32,
    assertion: ?u32,
    function: u32,
    offset: u32,
    stands_until: u32,
};

pub fn init(
    gpa: std.mem.Allocator,
    check_count_max: u32,
) std.mem.Allocator.Error!StandingChecks {
    assert(check_count_max > 0);

    const checks = try StaticAllocator.reserve(Check, gpa, check_count_max);

    assert(checks.len == check_count_max);

    return .{ .checks = checks, .count = 0 };
}

pub fn deinit(standing: *StandingChecks, gpa: std.mem.Allocator) void {
    assert(standing.count <= standing.checks.len);

    StaticAllocator.release(Check, gpa, standing.checks);
    standing.* = undefined;
}

pub fn clear(standing: *StandingChecks) void {
    standing.count = 0;

    assert(standing.checks.len > 0);
}

pub fn push(standing: *StandingChecks, check: *const Check) void {
    assert(check.offset < check.stands_until);

    standing.drop_ended(check.offset);

    assert(standing.count < standing.checks.len);

    if (standing.count > 0) assert(standing.checks[standing.count - 1].offset < check.offset);

    standing.checks[standing.count] = check.*;
    standing.count += 1;
}

pub fn drop_ended(standing: *StandingChecks, offset: u32) void {
    assert(standing.count <= standing.checks.len);

    for (0..standing.count) |_| {
        if (standing.checks[standing.count - 1].stands_until > offset) break;

        standing.count -= 1;
    }
}

pub fn held(standing: *StandingChecks) []Check {
    assert(standing.count <= standing.checks.len);

    return standing.checks[0..standing.count];
}

test "a check is dropped once its path has ended, and the ones around it stay" {
    var standing: StandingChecks = try .init(std.testing.allocator, 8);
    defer standing.deinit(std.testing.allocator);

    const outer: Check = .{
        .asleep_until = 2,
        .assertion = 1,
        .function = 0,
        .offset = 1,
        .stands_until = 90,
    };

    var inner = outer;
    inner.offset = 10;
    inner.stands_until = 20;

    var after = outer;
    after.offset = 30;

    standing.push(&outer);
    standing.push(&inner);

    try std.testing.expectEqual(2, standing.held().len);

    standing.push(&after);

    try std.testing.expectEqualSlices(Check, &.{ outer, after }, standing.held());

    standing.drop_ended(90);

    try std.testing.expectEqual(0, standing.held().len);
}
