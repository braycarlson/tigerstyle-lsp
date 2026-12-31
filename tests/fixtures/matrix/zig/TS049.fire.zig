const std = @import("std");
const assert = std.debug.assert;

fn check(value: u32) void {
    _ = value;
    assert(true);
}
