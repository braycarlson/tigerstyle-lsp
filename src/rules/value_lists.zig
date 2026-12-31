const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const stream = scylla.stream;
const testing = @import("testing.zig");
const Cursor = @import("value_targets.zig").Cursor;
const RecentType = @import("recent.zig").RecentType;
const Token = scylla.Token;
const View = scylla.View;

cursors: RecentType(u32, Cursor),
statement: ?Statement,

const ValueLists = @This();

pub const Statement = struct {
    assigned: u32,
    end: u32,
    start: u32,

    pub fn of(tokens: []const Token, start: u32) Statement {
        assert(start < tokens.len);

        const end = stream.statement_end(tokens, start);

        assert(start <= end);

        const assigned: u32 = for (tokens[start..end], start..) |token, index| {
            if (assigns(token)) break @intCast(index);
        } else end;

        return .{ .assigned = assigned, .end = end, .start = start };
    }

    fn holds(statement: *const Statement, position: u32) bool {
        assert(statement.start <= statement.assigned);
        assert(statement.assigned <= statement.end);

        if (position < statement.start) return false;
        if (position < statement.assigned) return true;
        return position == statement.assigned and position < statement.end;
    }
};

const round_count: u32 = 40;
pub const empty: ValueLists = .{ .cursors = .empty, .statement = null };

pub fn cursor_of(lists: *ValueLists, parent: View) *Cursor {
    assert(parent.index() < parent.node_count());

    const node = parent.index();
    const cursor = lists.cursors.find(node) orelse lists.cursors.insert(node, .of(parent));

    assert(cursor.parent.index() == node);

    return cursor;
}

pub fn statement_at(lists: *ValueLists, tokens: []const Token, position: u32) Statement {
    assert(position < tokens.len);

    if (lists.statement) |statement| {
        if (statement.holds(position)) return statement;
    }

    const statement: Statement = .of(tokens, position);

    lists.statement = statement;

    return statement;
}

fn assigns(token: Token) bool {
    if (token.is_punctuation(.assign)) return true;
    return token.is_punctuation(.assign_declare);
}

test "TIGER-1896 a remembered statement is the one that a new scan finds" {
    const source = "package p\n\nvar a, b, c = 1, 2, 3\n\nfunc run() {\n\td, e := 1, 2\n" ++
        "\tf = 3\n" ++
        "\tif g := run(d, e); g { h, i = i, h }\n\trun(d, e)\n\tj, k = 1, 2; l := 3\n" ++
        "\tm[run(1, 2)], n[\n\t\trun(func() { o = 1 }, 2),\n\t], p.q = 1, 2, 3\n}\n";

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const lists = fixture.context.value_lists().?;
    const tokens = fixture.context.tokens;
    const count: u32 = @intCast(tokens.len);
    var random: std.Random.DefaultPrng = .init(1896);

    for (0..count * round_count) |round| {
        const step: u32 = @intCast(round);
        const position = if (step < count) step else random.random().uintLessThan(u32, count);
        const statement = lists.statement_at(tokens, position);
        const plain: Statement = .of(tokens, position);

        try std.testing.expectEqual(plain.end, statement.end);
        try std.testing.expectEqual(plain.assigned, statement.assigned);
    }
}
