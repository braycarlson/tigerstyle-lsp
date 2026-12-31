const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Front = scylla.Front;
const View = scylla.View;

pub const Member = union(enum) {
    absent,
    node: View,
    unindexed,
};

const search_step_max: u32 = 33;

pub fn member_named(front: *const Front, scope: View, name: []const u8) Member {
    assert(name.len > 0);
    assert(scope.index() < front.node_count());

    const bindings = front.bindings();
    if (bindings == .empty) return .unindexed;

    const index = scope_opened_by(front, scope.index()) orelse return .unindexed;

    const bound = bindings.binding_newest(index, &.{ .name = name, .source = front.source }) orelse
        return .absent;

    const node = front.view(bindings.at(bound).node) orelse return .unindexed;
    const parent = node.parent() orelse return .unindexed;
    if (parent.index() != scope.index()) return .unindexed;
    return .{ .node = node };
}

pub fn scope_opened_by(front: *const Front, node: u32) ?u32 {
    const bindings = front.bindings();

    assert(bindings != .empty);
    assert(node < front.node_count());

    const count = bindings.scope_count();
    var first: u32 = 0;
    var after = count;

    for (0..search_step_max) |_| {
        if (first == after) break;

        const middle = first + @divTrunc(after - first, 2);

        if (bindings.scope_at(middle).node < node) {
            first = middle + 1;
        } else {
            after = middle;
        }
    }

    assert(first <= count);

    if (first == count) return null;
    if (bindings.scope_at(first).node != node) return null;
    return first;
}
