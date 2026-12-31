const std = @import("std");
const assert = std.debug.assert;

fn total(left: u32, right: u32) u32 {
    assert(left < 100);
    assert(right < 100);

    const sum = left + right;

    return sum;
}
