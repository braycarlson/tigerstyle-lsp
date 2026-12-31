const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");

silent: bool,

const Log = @This();

pub fn line(log: Log, comptime format: []const u8, arguments: anytype) void {
    comptime assert(format.len > 0);

    if (log.silent) return;

    scylla.log.line(format, arguments);
}
