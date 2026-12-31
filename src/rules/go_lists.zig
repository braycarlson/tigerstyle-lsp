const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const GoView = scylla.go.View;
const RecentType = @import("recent.zig").RecentType;
const View = scylla.View;

rows: RecentType(u32, Row),

const GoLists = @This();

pub const Place = struct {
    first: GoView,
    index: u32,
    name_count: u32,
    value: ?GoView,
};

pub const Row = struct {
    first: ?GoView,
    mark: ?u32,
    name: GoView,
    name_count: u32,
    name_first: GoView,
    place: u32,
    typed: ?GoView,
    value: ?GoView,
    value_count_is_one: bool,

    pub fn of(name: GoView) Row {
        assert(name.kind() == .ident);

        const statement = name.parent().?;
        const name_first = statement.child_first().?;
        const limit = statement.token_end();
        var last = name_first;
        var name_count: u32 = 1;

        for (0..statement.tree.count()) |_| {
            const separator = last.token_end();
            if (separator >= limit) break;
            if (statement.token_kind(separator) != .comma) break;

            last = sibling_behind(last) orelse break;
            name_count += 1;
        }

        const mark: ?u32 = if (last.token_end() < limit) last.token_end() else null;
        const behind = if (mark == null) null else sibling_behind(last);
        const is_typed = if (mark) |position| !separates(statement, position) else false;
        const first = if (is_typed) null else behind;

        return .{
            .first = first,
            .mark = mark,
            .name = name_first,
            .name_count = name_count,
            .name_first = name_first,
            .place = 0,
            .typed = if (is_typed) behind else null,
            .value = first,
            .value_count_is_one = if (first) |value| sibling_behind(value) == null else false,
        };
    }

    pub fn place_of(row: *Row, name: GoView) ?Place {
        assert(name.kind() == .ident);
        assert(name.parent().?.index() == row.name.parent().?.index());

        const first = row.first orelse return null;

        if (name.index() < row.name.index()) row.restart();

        for (row.place..row.name_count) |_| {
            if (row.name.index() == name.index()) break;

            row.name = sibling_behind(row.name) orelse return null;
            row.place += 1;
            row.value = if (row.value) |value| sibling_behind(value) else null;
        }

        if (row.name.index() != name.index()) {
            row.restart();

            return null;
        }

        assert(row.place < row.name_count);

        const is_shared = row.name_count > 1 and row.value_count_is_one;

        return .{
            .first = first,
            .index = row.place,
            .name_count = row.name_count,
            .value = if (is_shared) null else row.value,
        };
    }

    fn restart(row: *Row) void {
        assert(row.place < row.name_count + 1);
        assert(row.name.index() >= row.name_first.index());

        row.name = row.name_first;
        row.place = 0;
        row.value = row.first;
    }
};

pub const empty: GoLists = .{ .rows = .empty };

pub fn row_of(lists: *GoLists, name: GoView) *Row {
    assert(name.kind() == .ident);

    const statement = name.parent().?.index();

    return lists.rows.find(statement) orelse lists.rows.insert(statement, .of(name));
}

fn separates(statement: GoView, position: u32) bool {
    assert(position >= statement.token_start());
    assert(position < statement.token_end());

    return switch (statement.token_kind(position)) {
        .colon_equal, .equal => true,
        else => false,
    };
}

fn sibling_behind(node: GoView) ?GoView {
    assert(node.index() < node.tree.count());

    const view: View = .{ .go = node };
    const sibling = view.sibling_next() orelse return null;

    assert(sibling.index() > node.index());

    return sibling.go;
}
