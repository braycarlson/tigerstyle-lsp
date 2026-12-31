const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("context.zig");
const View = scylla.View;
pub const Bound = struct { parent: View, value: View };

pub const Cursor = struct {
    before: u32,
    expands_before: bool,
    expands_last: ?u32,
    follows_an_operator: bool,
    listed_count: ?u32,
    parent: View,
    target: ?View,
    target_count: ?u32,
    target_index: u32,
    value: View,

    pub fn of(parent: View) Cursor {
        assert(parent.index() < parent.node_count());

        return .{
            .before = 0,
            .expands_before = false,
            .expands_last = null,
            .follows_an_operator = false,
            .listed_count = null,
            .parent = parent,
            .target = target_leading(parent),
            .target_count = null,
            .target_index = 0,
            .value = parent.child_first().?,
        };
    }

    fn follows_a_value(cursor: *Cursor, value: View) bool {
        assert(cursor.parent.index() < value.index());

        cursor.seek(value);

        return cursor.follows_an_operator and cursor.before > 0;
    }

    fn index(cursor: *Cursor) u32 {
        assert(cursor.follows_an_operator);
        assert(cursor.target != null);

        if (!cursor.expands_before) return cursor.before;
        if (cursor.parent == .go) return cursor.before;
        if (cursor.expands_later()) return cursor.before;

        const target_count = cursor.target_count orelse
            listed_behind(target_leading(cursor.parent).?) + 1;

        const listed_count = cursor.listed_count orelse
            cursor.before + listed_behind(cursor.value) + 1;

        cursor.target_count = target_count;
        cursor.listed_count = listed_count;

        const position = cursor.before + (target_count -| listed_count);

        assert(position >= cursor.before);

        return position;
    }

    fn expands_later(cursor: *Cursor) bool {
        assert(cursor.expands_before);

        const expands_last = cursor.expands_last orelse expanding_last(cursor.parent);

        cursor.expands_last = expands_last;

        return expands_last > cursor.value.index();
    }

    fn seek(cursor: *Cursor, value: View) void {
        assert(value.parent().?.index() == cursor.parent.index());

        if (value.index() < cursor.value.index()) cursor.* = .of(cursor.parent);

        for (cursor.value.index()..value.index()) |_| {
            if (cursor.value.index() == value.index()) break;

            cursor.step(cursor.value.sibling_next().?);
        }

        assert(cursor.value.index() == value.index());
    }

    fn step(cursor: *Cursor, following: View) void {
        assert(cursor.value.index() < following.index());

        const separated = separation(&.{ .left = cursor.value, .right = following });

        if (separated == .operator) {
            cursor.before = 0;
            cursor.expands_before = false;
            cursor.follows_an_operator = true;
            cursor.listed_count = null;
        } else {
            if (separated == .comma) cursor.before += 1;
            if (may_expand(cursor.value)) cursor.expands_before = true;
        }

        cursor.value = following;
    }

    fn target_of(cursor: *Cursor, value: View) ?View {
        assert(cursor.parent.index() < value.index());

        cursor.seek(value);

        if (!cursor.follows_an_operator) return null;
        if (cursor.target == null) return null;

        const wanted = cursor.index();

        if (wanted < cursor.target_index) {
            cursor.target = target_leading(cursor.parent);
            cursor.target_index = 0;
        }

        for (cursor.target_index..wanted) |_| {
            cursor.target = target_after(cursor.target.?) orelse return null;
            cursor.target_index += 1;
        }

        assert(cursor.target_index == wanted);

        const target = cursor.target.?;

        return if (target.index() < value.index()) target else null;
    }
};

pub const Pair = struct { name: ?u32, value: View };

pub const Pairs = struct {
    expands_first: u32,
    expands_last: u32,
    passed: u32,
    target: View,
    target_count: u32,
    target_index: u32,
    value: ?View,
    value_count: u32,

    pub fn next(pairs: *Pairs) ?Pair {
        assert(pairs.passed <= pairs.value_count);
        assert(pairs.target_index < pairs.target_count);

        var value = pairs.value orelse return null;

        pairs.value = null;

        for (0..value.node_count()) |_| {
            const following = value.sibling_next() orelse break;

            if (separation(&.{ .left = value, .right = following }) != .none) {
                pairs.value = following;

                break;
            }

            value = following;
        }

        const index = pairs.passed;

        pairs.passed += 1;

        return .{ .name = pairs.name_at(index), .value = value };
    }

    pub fn of(statement: View) ?Pairs {
        assert(statement.index() < statement.node_count());

        if (!holds_a_list(statement)) return null;

        const first = target_leading(statement) orelse return null;
        const targets = run_of(first);
        const value = past_a_type(targets.following orelse return null) orelse return null;
        const values = run_of(value);
        if (values.following != null) return null;

        return .{
            .expands_first = values.expands_first,
            .expands_last = values.expands_last,
            .passed = 0,
            .target = first,
            .target_count = targets.count,
            .target_index = 0,
            .value = value,
            .value_count = values.count,
        };
    }

    fn name_at(pairs: *Pairs, index: u32) ?u32 {
        assert(index < pairs.value_count);

        const wanted = pairs.position_of(index) orelse return null;

        for (pairs.target_index..wanted) |_| {
            pairs.target = target_after(pairs.target) orelse return null;
            pairs.target_index += 1;
        }

        assert(pairs.target_index == wanted);

        if (pairs.target.category() != .name) return null;
        return pairs.target.token_start();
    }

    fn position_of(pairs: *const Pairs, index: u32) ?u32 {
        assert(index < pairs.value_count);

        if (pairs.value_count > pairs.target_count) return null;
        if (pairs.value_count == pairs.target_count) return index;
        if (index <= pairs.expands_first) return index;
        if (index <= pairs.expands_last) return null;

        const position = pairs.target_count - (pairs.value_count - index);

        assert(position > index);

        return position;
    }
};

const Reach = enum { element, inner, member, name };
const Run = struct { count: u32, expands_first: u32, expands_last: u32, following: ?View };
const Separation = enum { comma, none, operator };
const absent = std.math.maxInt(u32);
const quotes_length: u32 = 2;
const target_depth_max: u32 = 64;

pub fn follows_a_value(context: *const Context, bound: *const Bound) bool {
    assert(bound.parent == .go or bound.parent == .odin);
    assert(bound.parent.index() < bound.value.index());

    var alone: Cursor = undefined;

    return cursor_of(context, bound.parent, &alone).follows_a_value(bound.value);
}

pub fn holds_a_list(statement: View) bool {
    assert(statement.index() < statement.node_count());

    const is_a_statement = switch (statement.category()) {
        .assignment, .declaration => true,
        else => false,
    };

    if (!is_a_statement) return false;

    return switch (statement) {
        .go => true,
        .odin => |held| switch (held.kind()) {
            .field, .struct_field, .struct_member => false,
            else => true,
        },
        .javascript, .python, .rust, .zig => false,
    };
}

pub fn name_of(context: *const Context, bound: *const Bound) ?u32 {
    assert(bound.parent == .go or bound.parent == .odin);
    assert(bound.parent.index() < bound.value.index());

    var current = target_of(context, bound) orelse return null;

    for (0..target_depth_max) |_| {
        current = switch (reach_of(current)) {
            .element => element: {
                if (key_of(current)) |position| return position;

                break :element current.child_first() orelse return null;
            },
            .inner => current.child_first() orelse return null,
            .member => current.children().last() orelse return null,
            .name => return current.token_start(),
        };
    }

    return null;
}

pub fn variable_of(context: *const Context, bound: *const Bound) ?u32 {
    assert(bound.parent == .go or bound.parent == .odin);
    assert(bound.parent.index() < bound.value.index());

    const target = target_of(context, bound) orelse return null;

    return if (target.category() == .name) target.token_start() else null;
}

fn cursor_of(context: *const Context, parent: View, alone: *Cursor) *Cursor {
    assert(parent.index() < context.front.node_count());

    if (context.value_lists()) |lists| return lists.cursor_of(parent);

    alone.* = .of(parent);

    return alone;
}

fn expanding_last(parent: View) u32 {
    assert(parent.index() < parent.node_count());

    var children = parent.children();
    var found = parent.index();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (may_expand(child)) found = child.index();
    }

    return found;
}

fn key_of(indexed: View) ?u32 {
    assert(reach_of(indexed) == .element);

    const key = indexed.children().last() orelse return null;
    const position = key.token_start();
    const token = key.token_at(position);

    assert(key.index() > indexed.index());

    if (token.kind != .string) return null;
    if (token.length <= quotes_length) return null;
    return if (position + 1 == key.token_end()) position else null;
}

fn listed_behind(listed: View) u32 {
    assert(listed.index() < listed.node_count());

    var count: u32 = 0;
    var current = listed;

    for (0..listed.node_count()) |_| {
        const following = current.sibling_next() orelse break;

        switch (separation(&.{ .left = current, .right = following })) {
            .comma => count += 1,
            .none => {},
            .operator => break,
        }

        current = following;
    }

    assert(count <= current.index() - listed.index());

    return count;
}

fn may_expand(value: View) bool {
    assert(value.index() < value.node_count());

    return switch (value.category()) {
        .function, .lambda, .name, .value => false,
        else => true,
    };
}

fn past_a_type(listed: View) ?View {
    assert(listed.index() < listed.node_count());

    const is_a_type = switch (listed) {
        .odin => |held| held.kind() == .type,
        .go, .javascript, .python, .rust, .zig => false,
    };

    return if (is_a_type) listed.sibling_next() else listed;
}

fn reach_of(target: View) Reach {
    assert(target.index() < target.node_count());

    return switch (target) {
        .go => |held| switch (held.kind()) {
            .index_expr => .element,
            .paren_expr, .star_expr => .inner,
            .selector_expr => .member,
            else => .name,
        },
        .odin => |held| switch (held.kind()) {
            .address, .parenthesized_expression => .inner,
            .index_expression => .element,
            .member_expression => .member,
            else => .name,
        },
        .javascript, .python, .rust, .zig => unreachable,
    };
}

fn run_of(first: View) Run {
    assert(first.index() < first.node_count());

    var current = first;
    var run: Run = .{ .count = 1, .expands_first = absent, .expands_last = 0, .following = null };

    for (0..first.node_count()) |_| {
        if (may_expand(current)) {
            run.expands_first = @min(run.expands_first, run.count - 1);
            run.expands_last = run.count - 1;
        }

        const following = current.sibling_next() orelse return run;

        switch (separation(&.{ .left = current, .right = following })) {
            .comma => run.count += 1,
            .none => {},
            .operator => {
                run.following = following;

                return run;
            },
        }

        current = following;
    }

    return run;
}

fn separation(siblings: *const struct { left: View, right: View }) Separation {
    assert(siblings.left.index() < siblings.right.index());

    const start = siblings.left.token_end();
    var position = siblings.right.token_start();

    assert(start <= position);

    for (start..position) |_| {
        position -= 1;

        const token = siblings.left.token_at(position);
        if (token.kind == .comment) continue;
        return if (token.is_punctuation(.comma)) .comma else .operator;
    }

    return .none;
}

fn target_after(target: View) ?View {
    assert(target.index() < target.node_count());

    const following = target.sibling_next() orelse return null;
    if (separation(&.{ .left = target, .right = following }) != .comma) return null;
    return following;
}

fn target_leading(statement: View) ?View {
    assert(statement.index() < statement.node_count());

    var targets = statement.children();

    for (0..targets.remaining) |_| {
        const target = targets.next() orelse return null;
        if (target.category() != .attribute) return target;
    }

    return null;
}

fn target_of(context: *const Context, bound: *const Bound) ?View {
    assert(bound.parent.index() < bound.value.index());

    var alone: Cursor = undefined;

    return cursor_of(context, bound.parent, &alone).target_of(bound.value);
}
