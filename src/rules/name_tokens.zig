const std = @import("std");
const assert = std.debug.assert;
const Context = @import("context.zig");
const Positions = @import("../linter.zig").NamePostings.Positions;

context: *const Context,
name: []const u8,
positions: Positions,

const NameTokens = @This();

pub fn next(tokens: *NameTokens) ?u32 {
    for (0..tokens.positions.remaining()) |_| {
        const position = tokens.positions.next() orelse return null;
        if (tokens.holds(position)) return position;
    }

    assert(tokens.positions.remaining() == 0);

    return null;
}

pub fn next_last(tokens: *NameTokens) ?u32 {
    for (0..tokens.positions.remaining()) |_| {
        const position = tokens.positions.next_last() orelse return null;
        if (tokens.holds(position)) return position;
    }

    assert(tokens.positions.remaining() == 0);

    return null;
}

fn holds(tokens: *const NameTokens, position: u32) bool {
    assert(position < tokens.context.tokens.len);
    assert(tokens.name.len > 0);

    const token = tokens.context.tokens[position];
    if (token.kind != .identifier) return false;
    return std.mem.eql(u8, tokens.context.text(token), tokens.name);
}
