const std = @import("std");
const assert = std.debug.assert;

pub fn main() void {
    assert(helper() == 1);
}

fn helper() u32 {
    return 1;
}
