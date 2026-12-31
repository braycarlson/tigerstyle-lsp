const std = @import("std");

const List = struct {
    fn popOrNull(self: *List) ?u32 {
        _ = self;
        return null;
    }
};

fn drain(values: *List) void {
    std.debug.assert(values.popOrNull() != null);
}
