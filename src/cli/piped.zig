const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Buffer = scylla.Buffer;
const Log = @import("log.zig");

log: Log,
state: State,

const Piped = @This();
pub const ReadError = error{ Overflow, ReadFailed };
pub const State = enum { held, lost, unread, written };
const read_buffer_bytes: u32 = 1 << 12;

pub fn read(piped: *Piped, io: std.Io, target: *Buffer) ReadError!void {
    assert(piped.state == .unread);

    target.clear();

    var buffer: [read_buffer_bytes]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &buffer);

    piped.state = .lost;

    try target.read_from(&input.interface);

    piped.state = .held;

    assert(target.count() <= target.capacity());
}

pub fn send(piped: *Piped, io: std.Io, text: []const u8) bool {
    assert(piped.state == .held);
    assert(text.len <= std.math.maxInt(u32));

    std.Io.File.stdout().writeStreamingAll(io, text) catch {
        piped.log.line("standard output could not be written", .{});

        piped.state = .lost;

        return false;
    };

    piped.state = .written;

    return true;
}

pub fn settle(piped: *Piped, io: std.Io, target: *Buffer) void {
    if (piped.state == .unread) {
        piped.read(io, target) catch |err| switch (err) {
            error.Overflow, error.ReadFailed => {
                piped.log.line(
                    "standard input could not be read whole; none of it is written back",
                    .{},
                );

                return;
            },
        };
    }

    switch (piped.state) {
        .held => _ = piped.send(io, target.const_slice()),
        .lost, .written => {},
        .unread => unreachable,
    }

    assert(piped.state == .lost or piped.state == .written);
}
