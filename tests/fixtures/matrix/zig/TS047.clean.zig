const std = @import("std");
const assert = std.debug.assert;

fn check(flag: bool, value: u32) void {
    assert(!flag or value > 0);
}
