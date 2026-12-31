const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const ArrayType = scylla.ArrayType;
const Token = scylla.Token;

items: ArrayType(Token),

const CodeTokens = @This();

pub fn init(gpa: std.mem.Allocator, token_count_max: u32) std.mem.Allocator.Error!CodeTokens {
    assert(token_count_max > 0);

    const items: ArrayType(Token) = try .init(gpa, token_count_max);

    assert(items.empty());
    assert(items.capacity() == token_count_max);

    return .{ .items = items };
}

pub fn deinit(code_tokens: *CodeTokens, gpa: std.mem.Allocator) void {
    assert(code_tokens.items.count() <= code_tokens.items.capacity());

    code_tokens.items.deinit(gpa);
    code_tokens.* = undefined;
}

pub fn build(code_tokens: *CodeTokens, tokens: []const Token) void {
    assert(tokens.len <= code_tokens.items.capacity());

    code_tokens.items.clear();

    for (tokens) |token| {
        if (token.kind != .comment) code_tokens.items.push(token);
    }

    assert(code_tokens.items.count() <= tokens.len);
}

pub fn slice(code_tokens: *const CodeTokens) []const Token {
    const held = code_tokens.items.const_slice();

    assert(held.len <= code_tokens.items.capacity());
    if (held.len > 1) assert(held[0].offset < held[held.len - 1].offset);

    return held;
}

test CodeTokens {
    const gpa = std.testing.allocator;

    const tokens = [_]Token{
        .{ .kind = .comment, .length = 4, .offset = 0 },
        .{ .kind = .identifier, .length = 1, .offset = 5 },
        .{ .kind = .comment, .length = 4, .offset = 7 },
        .{ .kind = .identifier, .length = 2, .offset = 12 },
    };

    var code_tokens: CodeTokens = try .init(gpa, tokens.len);
    defer code_tokens.deinit(gpa);

    code_tokens.build(&tokens);

    try std.testing.expectEqualSlices(Token, &.{ tokens[1], tokens[3] }, code_tokens.slice());

    code_tokens.build(tokens[0..1]);

    try std.testing.expectEqual(@as(usize, 0), code_tokens.slice().len);
}
