const std = @import("std");
const assert = std.debug.assert;
const Context = @import("context.zig");
const search_step_max: u32 = 34;

pub fn innermost_at(context: *const Context, comptime ViewType: type, index: u32) ?ViewType {
    assert(index < context.tokens.len);

    if (context.front.node_count() == 0) return null;

    const root = context.front.root_as(ViewType);
    const nodes = root.tree.slice();
    var cursor = node_at_or_before(nodes, index);

    for (0..nodes.len) |_| {
        const held = cursor orelse return null;
        if (nodes[held].token_end > index) return root.at(held);

        cursor = root.tree.parent_of(held);
    }

    return null;
}

pub fn node_at_or_before(nodes: anytype, token_index: u32) ?u32 {
    assert(nodes.len <= std.math.maxInt(u32));

    if (nodes.len == 0) return null;
    if (nodes[0].token_start > token_index) return null;

    var low: u32 = 0;
    var high: u32 = @intCast(nodes.len);

    for (0..search_step_max) |_| {
        if (low + 1 >= high) break;

        const middle = low + (high - low) / 2;

        if (nodes[middle].token_start <= token_index) {
            low = middle;
        } else {
            high = middle;
        }
    } else unreachable;

    assert(low < nodes.len);
    assert(nodes[low].token_start <= token_index);

    return low;
}
