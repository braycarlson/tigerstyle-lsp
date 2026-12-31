const std = @import("std");
const assert = std.debug.assert;

fn check(value: u32) void {
    assert(value > 0);
}
