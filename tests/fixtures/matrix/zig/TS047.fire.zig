const std = @import("std");
const assert = std.debug.assert;

fn check(flag: bool, value: u32) void {
    if (flag) {
        assert(value > 0);
    }
}
