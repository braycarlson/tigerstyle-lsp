const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const callbacks = @import("no_recursion_callbacks.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const PythonView = scylla.python.View;

pub const Leaves = struct {
    count: u32,
    index: u32,
    work: [leaf_count_max]PythonView,

    pub fn of(target: PythonView) Leaves {
        assert(target.index() < target.tree.count());

        var leaves: Leaves = .{ .count = 1, .index = 0, .work = undefined };

        leaves.work[0] = target;

        return leaves;
    }

    pub fn next(leaves: *Leaves) ?PythonView {
        assert(leaves.count <= leaf_count_max);
        assert(leaves.index <= leaves.count);

        if (leaves.index == leaves.count) return null;

        const leaf = callbacks.unwrap_parentheses(leaves.work[leaves.index]);

        leaves.index += 1;

        switch (leaf.kind()) {
            .list, .starred, .tuple => leaves.push_children(leaf),
            else => {},
        }

        return leaf;
    }

    fn push_children(leaves: *Leaves, parent: PythonView) void {
        assert(leaves.count > 0);
        assert(parent.index() < parent.tree.count());

        var children = parent.children();

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (leaves.count == leaf_count_max) break;

            leaves.work[leaves.count] = child;
            leaves.count += 1;
        }
    }
};

pub const Mentions = struct {
    count: u32 = 0,
    rows: []Mention,
    state: enum { absent, overflowed, sorted } = .absent,

    pub const Mention = struct {
        hash: u32,
        node: u32,

        fn less(_: void, left: Mention, right: Mention) bool {
            if (left.hash != right.hash) return left.hash < right.hash;
            return left.node < right.node;
        }

        fn precedes(bound: Mention, row: Mention) bool {
            return less({}, row, bound);
        }
    };

    pub const Query = struct {
        first: u32,
        stop: u32,
        text: []const u8,
    };

    pub fn between(mentions: *const Mentions, query: *const Query) []const Mention {
        assert(mentions.state == .sorted);
        assert(query.first <= query.stop);

        const hash = hash_of(query.text);
        const rows = mentions.rows[0..mentions.count];
        const lower: Mention = .{ .hash = hash, .node = query.first };
        const upper: Mention = .{ .hash = hash, .node = query.stop };
        const first = std.sort.partitionPoint(Mention, rows, lower, Mention.precedes);
        const stop = std.sort.partitionPoint(Mention, rows, upper, Mention.precedes);

        return rows[first..stop];
    }

    pub fn prepare(mentions: *Mentions, context: *const Context) bool {
        assert(context.front.language == .python);
        assert(mentions.count <= mentions.rows.len);

        if (mentions.state == .absent) mentions.collect(context);

        return mentions.state == .sorted;
    }

    fn collect(mentions: *Mentions, context: *const Context) void {
        assert(mentions.count == 0);
        assert(mentions.state == .absent);

        mentions.state = .sorted;

        for (0..context.front.node_count()) |position| {
            mentions.node_collect(context, context.view(@intCast(position)).python);

            if (mentions.state == .overflowed) return;
        }

        std.sort.pdq(Mention, mentions.rows[0..mentions.count], {}, Mention.less);
    }

    fn leaves_collect(
        mentions: *Mentions,
        context: *const Context,
        options: *const struct { node: PythonView, target: PythonView },
    ) void {
        assert(options.node.index() < options.target.index());
        assert(options.target.span().end() <= context.source.len);

        var leaves: Leaves = .of(options.target);

        for (0..leaf_count_max) |_| {
            const leaf = leaves.next() orelse break;

            mentions.push(options.node, leaf.text(context.source));
        }
    }

    fn node_collect(mentions: *Mentions, context: *const Context, node: PythonView) void {
        assert(mentions.state == .sorted);
        assert(node.index() < context.front.node_count());

        switch (node.kind()) {
            .ann_assign, .async_for, .aug_assign, .delete, .@"for", .named_expr => {
                const target = node.child_first() orelse return;

                mentions.leaves_collect(context, &.{ .node = node, .target = target });
            },
            .assign => {
                const assign = node.as_assign() orelse return;
                var targets = assign.targets();

                for (0..targets.remaining) |_| {
                    const target = targets.next() orelse break;

                    mentions.leaves_collect(context, &.{ .node = node, .target = target });
                }
            },
            .call => {
                const subject = isinstance_subject(context, node) orelse return;

                mentions.push(node, subject.text(context.source));
            },
            .except_handler, .match_as, .match_mapping, .match_star => {
                var positions = node.positions_of(.identifier);

                for (0..positions.remaining) |_| {
                    const position = positions.next() orelse break;

                    mentions.push(node, node.token_at(position).text(context.source));
                }
            },
            .with_item => {
                const target = node.child_at(1) orelse return;

                mentions.leaves_collect(context, &.{ .node = node, .target = target });
            },
            else => {},
        }
    }

    fn push(mentions: *Mentions, node: PythonView, text: []const u8) void {
        assert(mentions.count <= mentions.rows.len);
        assert(text.len <= std.math.maxInt(u32));

        if (mentions.count == mentions.rows.len) {
            mentions.state = .overflowed;
            return;
        }

        mentions.rows[mentions.count] = .{ .hash = hash_of(text), .node = node.index() };
        mentions.count += 1;
    }
};

const leaf_count_max: u32 = 16;
pub const mention_count_max: u32 = 8_192;
const type_test_name = "isinstance";

pub fn isinstance_subject(context: *const Context, node: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(node.kind() == .call);

    const call = node.as_call() orelse return null;
    const callee = call.callee() orelse return null;
    if (callee.kind() != .name_node) return null;
    if (!std.mem.eql(u8, callee.text(context.source), type_test_name)) return null;

    const subject = callbacks.positional_argument(call, 0) orelse return null;
    return callbacks.unwrap_parentheses(subject);
}

fn hash_of(text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));

    return std.hash.Fnv1a_32.hash(scan.trim_ascii(text));
}
