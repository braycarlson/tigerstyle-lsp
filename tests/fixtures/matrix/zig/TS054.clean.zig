const std = @import("std");

fn work(value: u32) void {
    _ = value;
}

fn run(value: u32) void {
    std.debug.assert(value > 0);
    work(value);
}
