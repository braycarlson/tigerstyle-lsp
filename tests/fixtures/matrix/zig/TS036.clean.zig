const std = @import("std");

const List = struct {
    fn count(self: *const List) u32 {
        _ = self;
        return 0;
    }
};

fn drain(values: *List) void {
    std.debug.assert(values.count() > 0);
}
