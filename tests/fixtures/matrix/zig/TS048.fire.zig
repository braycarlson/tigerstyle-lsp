const std = @import("std");
const assert = std.debug.assert;

fn helper() u32 {
    return 1;
}

pub fn main() void {
    assert(helper() == 1);
}
