const std = @import("std");
const assert = std.debug.assert;

fn spin(limit: u32) void {
    var index: u32 = 0;

    while (index < limit) : (index += 1) {
        assert(limit > 0);
    }
}
