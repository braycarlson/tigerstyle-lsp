const std = @import("std");
const assert = std.debug.assert;

fn check(first: u32, second: u32) void {
    assert(first > 0);
    assert(second > 0);
}
