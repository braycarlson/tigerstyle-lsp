const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("../context.zig");
const PythonView = scylla.python.View;
const Semantic = scylla.python.Semantic;

pub const NodeSet = struct {
    count: u32 = 0,
    items: [declaration_candidates_max]u32 = undefined,

    pub fn push(set: *NodeSet, node: u32) void {
        assert(set.count <= declaration_candidates_max);
        assert(node < semantic_none);

        for (set.items[0..set.count]) |held| {
            if (held == node) return;
        }

        if (set.count >= declaration_candidates_max) return;

        set.items[set.count] = node;
        set.count += 1;
    }

    pub fn slice(set: *const NodeSet) []const u32 {
        assert(set.count <= declaration_candidates_max);

        return set.items[0..set.count];
    }
};

pub const UnpackSlot = struct {
    count_min: u32,
    index: u32,
    is_exact: bool,
    is_from_end: bool,
    is_starred: bool,
};

const declaration_candidates_max: u32 = 32;
const semantic_none: u32 = std.math.maxInt(u32);
const unpack_depth_max: u32 = 16;

pub fn binding_assigned_value(name_node: PythonView) ?PythonView {
    assert(name_node.kind() == .name_node);
    assert(name_node.index() < name_node.tree.count());

    return target_assigned_value(name_node);
}

pub fn target_assigned_value(target: PythonView) ?PythonView {
    assert(target.kind() == .attribute or target.kind() == .name_node);
    assert(target.index() < target.tree.count());

    var steps: [unpack_depth_max]UnpackSlot = undefined;
    var step_count: u32 = 0;
    var child = target;

    for (0..unpack_depth_max * 2) |_| {
        const parent = child.parent() orelse return null;

        switch (parent.kind()) {
            .parenthesized => child = parent,
            .list, .tuple => {
                if (step_count >= unpack_depth_max) return null;

                const slot = unpack_slot_of(parent, child.index()) orelse return null;
                if (slot.is_starred) return null;

                steps[step_count] = slot;
                step_count += 1;
                child = parent;
            },
            .assign => {
                const assign = parent.as_assign() orelse return null;
                const value = assign.value() orelse return null;
                if (value.index() == child.index()) return null;
                return unpack_value(value, steps[0..step_count]);
            },
            .ann_assign => {
                if (step_count != 0) return null;

                const first = parent.child_first() orelse return null;
                if (first.index() != child.index()) return null;

                const assign = parent.as_assign() orelse return null;
                return assign.value();
            },
            .named_expr => {
                if (step_count != 0) return null;

                const first = parent.child_first() orelse return null;
                if (first.index() != child.index()) return null;
                return parent.child_at(1);
            },
            else => return null,
        }
    }

    return null;
}

pub fn declaration_candidates(
    context: *const Context,
    semantic: *const Semantic,
    name_view: PythonView,
) NodeSet {
    assert(context.front.language == .python);
    assert(name_view.kind() == .name_node);

    const reference_index = semantic.reference_bound_named(name_view.span()) orelse return .{};
    const reference = semantic.reference_at(reference_index);

    const bound_index = switch (reference.resolution) {
        .bound => |held| held,
        else => return .{},
    };

    assert(bound_index < semantic.count());

    const flow = if (context.front.tables.python.flow) |*held| held else return .{};
    var sites: [declaration_candidates_max]u32 = undefined;
    var result: NodeSet = .{};

    for (flow.sites_reaching(semantic, reference_index, &sites)) |site| {
        const node = flow.sites.get(site).node;
        if (node < context.front.node_count()) result.push(node);
    }

    return result;
}

pub fn selected_declaration(context: *const Context, name_view: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(name_view.kind() == .name_node);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return null,
    };

    const candidates = declaration_candidates(context, semantic, name_view);
    if (candidates.count == 0) return null;

    const reference = semantic.reference_bound_named(name_view.span()) orelse return null;
    const flow = if (context.front.tables.python.flow) |*held| held else return null;

    if (flow.is_deferred(semantic, reference)) {
        for (candidates.slice()) |node| {
            const declaration = context.view(node).python;
            if (declaration.kind() == .class_def) return declaration;
        }

        return context.view(candidates.items[0]).python;
    }

    var selected: ?u32 = null;

    for (candidates.slice()) |node| {
        if (node >= name_view.index()) continue;

        if (assignment_reads(&.{ .name_view = name_view, .target = context.view(node).python })) {
            continue;
        }

        if (node > selected orelse 0) selected = node;
    }

    return context.view(selected orelse candidates.items[0]).python;
}

fn assignment_reads(options: *const struct { name_view: PythonView, target: PythonView }) bool {
    assert(options.target.index() < options.name_view.index());
    assert(options.name_view.kind() == .name_node);

    var child = options.target;

    if (child.kind() != .name_node) return false;

    for (0..unpack_depth_max * 2) |_| {
        const parent = child.parent() orelse return false;

        switch (parent.kind()) {
            .list, .parenthesized, .starred, .tuple => child = parent,
            .ann_assign, .assign, .aug_assign, .named_expr => {
                return parent.span().contains(options.name_view.span().offset);
            },
            else => return false,
        }
    }

    return false;
}

pub fn unpack_slot_of(container: PythonView, target_index: u32) ?UnpackSlot {
    assert(container.kind() == .list or container.kind() == .tuple);
    assert(target_index < container.tree.count());

    var children = container.children();
    var count: u32 = 0;
    var found: ?u32 = null;
    var star_at: ?u32 = null;

    for (0..container.tree.count()) |_| {
        const item = children.next() orelse break;

        if (item.kind() == .starred) {
            if (star_at != null) return null;

            star_at = count;
        }

        if (item.index() == target_index) found = count;

        count += 1;
    }

    const position = found orelse return null;

    if (star_at) |star| {
        assert(count >= 1);

        const is_from_end = position > star;

        return .{
            .count_min = count - 1,
            .index = if (is_from_end) count - 1 - position else position,
            .is_exact = false,
            .is_from_end = is_from_end,
            .is_starred = position == star,
        };
    }

    return .{
        .count_min = count,
        .index = position,
        .is_exact = true,
        .is_from_end = false,
        .is_starred = false,
    };
}

fn unpack_value(root: PythonView, steps: []const UnpackSlot) ?PythonView {
    assert(root.index() < root.tree.count());
    assert(steps.len <= unpack_depth_max);

    var current = root;
    var depth = steps.len;

    for (0..steps.len) |_| {
        depth -= 1;
        current = current.unwrap_parenthesized();
        current = unpack_element(current, steps[depth]) orelse return null;
    }

    return current;
}

pub fn unpack_element(sequence: PythonView, step: UnpackSlot) ?PythonView {
    assert(sequence.index() < sequence.tree.count());
    assert(!step.is_starred);
    assert(step.index < step.count_min);

    switch (sequence.kind()) {
        .list, .tuple => {},
        else => return null,
    }

    var children = sequence.children();
    var count: u32 = 0;
    var star_first: ?u32 = null;
    var star_last: ?u32 = null;

    for (0..sequence.tree.count()) |_| {
        const item = children.next() orelse break;

        if (item.kind() == .starred) {
            if (star_first == null) star_first = count;

            star_last = count;
        }

        count += 1;
    }

    if (star_first == null) {
        if (count < step.count_min) return null;

        if (step.is_exact) {
            if (count != step.count_min) return null;
        }
    }

    const target_position = unpack_position(count, step, .{
        .star_first = star_first,
        .star_last = star_last,
    }) orelse return null;

    return sequence.child_at(target_position);
}

fn unpack_position(
    count: u32,
    step: UnpackSlot,
    options: struct { star_first: ?u32, star_last: ?u32 },
) ?u32 {
    assert(count > 0);
    assert(step.index < step.count_min);

    if (options.star_first) |first| {
        assert(options.star_last != null);
        assert(first <= options.star_last.?);
        assert(options.star_last.? < count);
    } else {
        assert(options.star_last == null);
        assert(count >= step.count_min);
    }

    if (step.is_from_end) {
        if (step.index >= count) return null;

        const position = count - 1 - step.index;

        if (options.star_last) |star| {
            if (star >= position) return null;
        }

        assert(position < count);

        return position;
    }

    if (step.index >= count) return null;

    if (options.star_first) |star| {
        if (star > step.index) return step.index;
        if (!step.is_exact) return null;

        const from_end = step.count_min - 1 - step.index;
        if (from_end >= count) return null;

        const position = count - 1 - from_end;
        if (options.star_last.? >= position) return null;

        assert(position < count);

        return position;
    }

    return step.index;
}

test "python unpacked aliases close cycles while overwritten or mismatched slots stay quiet" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const tuple_unpack = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "h, k = g, None\n";

    const list_unpack = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "[h] = [g]\n";

    const parenthesized = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "(h) = g\n";

    const nested_unpack = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "a, (b, h) = None, (None, g)\n";

    const starred_unpack = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "a, *rest, h = 1, 2, g\n";

    const lambda_unpack = "def f(n):\n    return h(n)\n\n\nh, k = (lambda n: f(n - 1)), None\n";

    const overwritten = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "def leaf(n):\n    return n\n\n\nh, k = g, None\nh, k = leaf, None\n";

    const wrong_slot = "def f(n):\n    return h(n)\n\n\ndef g(n):\n    return f(n - 1)\n\n\n" ++
        "def leaf(n):\n    return n\n\n\nh, k = leaf, g\n";

    try testing.expect_anchors(no_recursion, .python, tuple_unpack, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, list_unpack, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, parenthesized, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, nested_unpack, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, starred_unpack, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, lambda_unpack, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_quiet(no_recursion, .python, overwritten);
    try testing.expect_quiet(no_recursion, .python, wrong_slot);
}

test "python global and nonlocal rebindings close cycles while local or dominating stores stay" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const global_before_def = "def f(n):\n    return g(n)\n\n\ndef install():\n" ++
        "    global g\n    g = f\n\n\ndef g(n):\n    return n\n";

    const global_after_def = "def g(n):\n    return n\n\n\ndef f(n):\n    return g(n)\n\n\n" ++
        "def install():\n    global g\n    g = f\n";

    const nonlocal_rebind = "def outer():\n    def f(n):\n        return g(n)\n\n" ++
        "    def install():\n        nonlocal g\n        g = f\n\n" ++
        "    def g(n):\n        return n\n";

    const global_mutual = "def f(n):\n    return g(n)\n\n\ndef h(n):\n    return f(n - 1)\n\n\n" ++
        "def install():\n    global g\n    g = h\n\n\ndef g(n):\n    return n\n";

    const global_unpacked = "def f(n):\n    return g(n)\n\n\ndef install():\n" ++
        "    global g\n    g, k = f, None\n\n\ndef g(n):\n    return n\n";

    const global_def = "def f(n):\n    return g(n)\n\n\ndef install():\n    global g\n" ++
        "    def g(n):\n        return f(n - 1)\n\n\ndef g(n):\n    return n\n";

    const global_then_unpack = "def f(n):\n    return g(n)\n\n\ndef install():\n" ++
        "    global g\n    g = h\n\n\ndef g(n):\n    return n\n\n\nh, k = f, None\n";

    const local_only = "def f(n):\n    return g(n)\n\n\ndef install():\n    g = f\n\n\n" ++
        "def g(n):\n    return n\n";

    const dominating_store = "def leaf(n):\n    return n\n\n\ndef g(n):\n" ++
        "    return f(n - 1)\n\n\ndef f(n):\n    global g\n    g = leaf\n    return g(n)\n";

    const non_recursive_global = "def leaf(n):\n    return n\n\n\ndef f(n):\n" ++
        "    return g(n)\n\n\ndef install():\n    global g\n    g = leaf\n\n\n" ++
        "def g(n):\n    return n\n";

    try testing.expect_anchors(no_recursion, .python, global_before_def, &.{.{ 2, 12 }});
    try testing.expect_anchors(no_recursion, .python, global_after_def, &.{.{ 6, 12 }});
    try testing.expect_anchors(no_recursion, .python, nonlocal_rebind, &.{.{ 3, 16 }});
    try testing.expect_anchors(no_recursion, .python, global_mutual, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, global_unpacked, &.{.{ 2, 12 }});
    try testing.expect_anchors(no_recursion, .python, global_def, &.{ .{ 1, 1 }, .{ 7, 5 } });
    try testing.expect_anchors(no_recursion, .python, global_then_unpack, &.{.{ 2, 12 }});
    try testing.expect_quiet(no_recursion, .python, local_only);
    try testing.expect_quiet(no_recursion, .python, dominating_store);
    try testing.expect_quiet(no_recursion, .python, non_recursive_global);
}

test "TIGER-691 sequential or non-exclusive closure rewraps recurse while exclusive ones stay" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const two_in_row =
        \\def install(fn):
        \\    original = fn
        \\
        \\    def wrap_once(value):
        \\        return original(value)
        \\
        \\    fn = wrap_once
        \\    original = fn
        \\
        \\    def wrap_once(value):
        \\        return original(value)
        \\
        \\    fn = wrap_once
        \\    return fn
        \\
    ;

    const two_ifs =
        \\def install(fn, a, b):
        \\    if a:
        \\        original = fn
        \\
        \\        def wrap_once(value):
        \\            return original(value)
        \\
        \\        fn = wrap_once
        \\
        \\    if b:
        \\        original = fn
        \\
        \\        def wrap_once(value):
        \\            return original(value)
        \\
        \\        fn = wrap_once
        \\
        \\    return fn
        \\
    ;

    const module_two_in_row =
        \\def fn(value):
        \\    return value
        \\
        \\
        \\original = fn
        \\
        \\
        \\def wrap_once(value):
        \\    return original(value)
        \\
        \\
        \\fn = wrap_once
        \\original = fn
        \\
        \\
        \\def wrap_twice(value):
        \\    return original(value)
        \\
        \\
        \\fn = wrap_twice
        \\
    ;

    const redefined_two_ifs =
        \\import sys
        \\
        \\
        \\def add(value):
        \\    return value
        \\
        \\
        \\if sys.argv:
        \\    _add = add
        \\
        \\    def add(value):
        \\        return _add(value) + 1
        \\
        \\if sys.argv:
        \\    _add = add
        \\
        \\    def add(value):
        \\        return _add(value) + 2
        \\
    ;

    const distinct_names =
        \\def install(fn):
        \\    first = fn
        \\
        \\    def wrap_once(value):
        \\        return first(value)
        \\
        \\    fn = wrap_once
        \\    second = fn
        \\
        \\    def wrap_twice(value):
        \\        return second(value)
        \\
        \\    fn = wrap_twice
        \\    return fn
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, two_in_row, &.{.{ 5, 16 }});
    try testing.expect_anchors(no_recursion, .python, two_ifs, &.{.{ 6, 20 }});
    try testing.expect_anchors(no_recursion, .python, module_two_in_row, &.{.{ 9, 12 }});
    try testing.expect_anchors(no_recursion, .python, redefined_two_ifs, &.{.{ 12, 16 }});
    try testing.expect_quiet(no_recursion, .python, distinct_names);
}

test "SCYLLA-380 a store in a loop leaves the def live and a class replaces its import" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const stored_in_for =
        \\def other(n):
        \\    return 0
        \\
        \\
        \\def f(n):
        \\    global f
        \\    for _ in range(n):
        \\        f = other
        \\    return f(n)
        \\
    ;

    const stored_with =
        \\def other(n, lock):
        \\    return 0
        \\
        \\
        \\def f(n, lock):
        \\    global f
        \\    with lock:
        \\        f = other
        \\    return f(n, lock)
        \\
    ;

    const class_after_import =
        \\from x import Transform
        \\
        \\
        \\class Mixin:
        \\    def resolve(self, *args):
        \\        return Transform(1).resolve(*args)
        \\
        \\
        \\class Transform(Mixin):
        \\    pass
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, stored_in_for, &.{.{ 9, 12 }});
    try testing.expect_quiet(no_recursion, .python, stored_with);
    try testing.expect_anchors(no_recursion, .python, class_after_import, &.{.{ 6, 16 }});
}

test "SCYLLA-380 a value a loop rebinds keeps the type it had before the loop" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const narrowed =
        \\class Type:
        \\    def expand(self) -> Type:
        \\        return split(self.args)
        \\
        \\
        \\class Guard(Type):
        \\    def __init__(self, held: Type) -> None:
        \\        self.held = held
        \\
        \\
        \\def proper(value: Type | None):
        \\    if isinstance(value, Guard):
        \\        value = value.held
        \\    while value:
        \\        value = value.expand()
        \\    return value
        \\
        \\
        \\def split(values):
        \\    return proper(values)
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, narrowed, &.{
        .{ 2, 5 },
        .{ 11, 1 },
        .{ 19, 1 },
    });
}

test "SCYLLA-541 class body aliases bound by unpacking close python cycles" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const unpacked =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h, k = g, None
        \\
    ;

    const listed =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    [h] = [g]
        \\
    ;

    const other_value =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h, k = None, g
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, unpacked, &.{ .{ 2, 5 }, .{ 5, 5 } });
    try testing.expect_anchors(no_recursion, .python, listed, &.{ .{ 2, 5 }, .{ 5, 5 } });
    try testing.expect_quiet(no_recursion, .python, other_value);
}

test "SCYLLA-541 the class alias live at the end of the class body decides the cycle" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const nested =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h_, (h, k) = None, (g, None)
        \\
    ;

    const parenthesized =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    (h), k = g, None
        \\
    ;

    const starred =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    *r, h = None, g
        \\
    ;

    const starred_tail =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h, *k = g, 1, 2
        \\
    ;

    const chained =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    k = h = g
        \\
    ;

    const choice =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h = g if flag else None
        \\
    ;

    const annotated =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h: object = g
        \\
    ;

    const named =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    z = (h := g)
        \\
    ;

    const conditional =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    if True:
        \\        h, k = g, None
        \\
    ;

    const swapped =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h, k = None, g
        \\    h, k = k, h
        \\
    ;

    const unpacked_cleared =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h, k = g, None
        \\    h = None
        \\
    ;

    const plain_cleared =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h = g
        \\    h = None
        \\
    ;

    const redefined =
        \\class C:
        \\    def f(self, n):
        \\        return self.h(n)
        \\
        \\    def g(self, n):
        \\        return self.f(n - 1)
        \\
        \\    h, k = g, None
        \\    def h(self, n):
        \\        return 0
        \\
    ;

    const closing = [_][]const u8{
        nested,
        parenthesized,
        starred,
        starred_tail,
        chained,
        choice,
        annotated,
        named,
        conditional,
        swapped,
    };

    for (closing) |source| {
        try testing.expect_anchors(no_recursion, .python, source, &.{ .{ 2, 5 }, .{ 5, 5 } });
    }

    const open = [_][]const u8{ unpacked_cleared, plain_cleared, redefined };

    for (open) |source| try testing.expect_quiet(no_recursion, .python, source);
}

test "TIGER-836 a call running between two post-definitions keeps the earlier definition live" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const between_direct =
        \\def f(n):
        \\    return g(n)
        \\
        \\
        \\def g(n):
        \\    return f(n - 1)
        \\
        \\
        \\f(3)
        \\
        \\
        \\def g(n):
        \\    return n
        \\
    ;

    const between_via_h =
        \\def f(n):
        \\    return g(n)
        \\
        \\
        \\def g(n):
        \\    if n <= 0:
        \\        return 0
        \\    return f(n - 1)
        \\
        \\
        \\def h():
        \\    return f(3)
        \\
        \\
        \\h()
        \\
        \\
        \\def g(n):
        \\    return n
        \\
    ;

    const between_comp =
        \\def f(n):
        \\    return g(n)
        \\
        \\
        \\def g(n):
        \\    return f(n - 1)
        \\
        \\
        \\result = [f(k) for k in range(0)]
        \\
        \\
        \\def g(n):
        \\    return n
        \\
    ;

    const after_second =
        \\def f(n):
        \\    return g(n)
        \\
        \\
        \\def g(n):
        \\    return f(n - 1)
        \\
        \\
        \\def g(n):
        \\    return n
        \\
        \\
        \\f(3)
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, between_direct, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, between_via_h, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_anchors(no_recursion, .python, between_comp, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_quiet(no_recursion, .python, after_second);
}

test "TIGER-320 aliased stdlib higher-order imports close python cycles" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const ft_reduce =
        \\import functools as ft
        \\
        \\
        \\def walk(total, node):
        \\    return ft.reduce(walk, node.kids, total + 1)
        \\
    ;

    const fold_alias =
        \\from functools import reduce as fold
        \\
        \\
        \\def walk(total, node):
        \\    return fold(walk, node.kids, total + 1)
        \\
    ;

    const it_starmap =
        \\import itertools as it
        \\
        \\
        \\def walk(depth, node):
        \\    return sum(it.starmap(walk, node.pairs)) + depth
        \\
    ;

    const hq_nsmallest =
        \\import heapq as hq
        \\
        \\
        \\def walk(node):
        \\    return len(hq.nsmallest(2, node.kids, key=walk))
        \\
    ;

    const quiet_foreign =
        \\from other import reduce as fold
        \\
        \\
        \\def walk(total, node):
        \\    return fold(walk, node.kids, total + 1)
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, ft_reduce, &.{.{ 5, 12 }});
    try testing.expect_anchors(no_recursion, .python, fold_alias, &.{.{ 5, 12 }});
    try testing.expect_anchors(no_recursion, .python, it_starmap, &.{.{ 5, 16 }});
    try testing.expect_anchors(no_recursion, .python, hq_nsmallest, &.{.{ 5, 16 }});
    try testing.expect_quiet(no_recursion, .python, quiet_foreign);
}

test "TIGER-321 tuple unpacking and starred parameter annotations carry python types" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const tuple_self =
        \\class Node:
        \\    def __init__(self, left: "Node | None", right: "Node | None"):
        \\        self.left, self.right = left, right
        \\
        \\    def walk(self):
        \\        if self.left:
        \\            self.left.walk()
        \\
    ;

    const list_self =
        \\class Node:
        \\    def __init__(self, left: "Node | None", right: "Node | None"):
        \\        [self.left, self.right] = [left, right]
        \\
        \\    def walk(self):
        \\        if self.left:
        \\            self.left.walk()
        \\
    ;

    const local_tuple =
        \\class Node:
        \\    kid: "Node | None"
        \\
        \\    def walk(self):
        \\        kid, other = self.kid, 1
        \\        if kid:
        \\            kid.walk()
        \\
    ;

    const star_arguments =
        \\class Node:
        \\    def __init__(self, *kids: "Node"):
        \\        self.kids = kids
        \\
        \\    def walk(self):
        \\        for kid in self.kids:
        \\            kid.walk()
        \\
    ;

    const keywords =
        \\class Node:
        \\    def __init__(self, **kids: "Node"):
        \\        self.kids = kids
        \\
        \\    def walk(self):
        \\        for kid in self.kids.values():
        \\            kid.walk()
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, tuple_self, &.{.{ 7, 13 }});
    try testing.expect_anchors(no_recursion, .python, list_self, &.{.{ 7, 13 }});
    try testing.expect_anchors(no_recursion, .python, local_tuple, &.{.{ 7, 13 }});
    try testing.expect_anchors(no_recursion, .python, star_arguments, &.{.{ 7, 13 }});
    try testing.expect_anchors(no_recursion, .python, keywords, &.{.{ 7, 13 }});
}

test "TIGER-681 python collection displays keep element types without aliasing self" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const quiet =
        \\class Node:
        \\    kid: "Node"
        \\
        \\    def index(self, value):
        \\        items = [self, value]
        \\        _ = items.index(value)
        \\        _ = [*self].index(value)
        \\        _ = (*self,).index(value)
        \\        return [self].index(value)
        \\
        \\    def union(self, other):
        \\        return {*self}.union(other)
        \\
        \\    def count(self, value):
        \\        return [self.kid].count(value)
        \\
    ;

    const element =
        \\class Node:
        \\    def walk(self, n):
        \\        return [self][0].walk(n - 1)
        \\
    ;

    const second_element =
        \\class Other:
        \\    def walk(self, n):
        \\        return n
        \\
        \\
        \\class Node:
        \\    def walk(self, other: Other, n):
        \\        _ = (self, other)[1].walk(n)
        \\        return [other, self][1].walk(n - 1)
        \\
    ;

    try testing.expect_quiet(no_recursion, .python, quiet);
    try testing.expect_anchors(no_recursion, .python, element, &.{.{ 3, 16 }});
    try testing.expect_anchors(no_recursion, .python, second_element, &.{.{ 9, 16 }});
}

test "TIGER-1710 qualified foreign type annotations do not bind file classes" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const quiet_foreign =
        \\import other
        \\
        \\
        \\class Other:
        \\    def walk(self):
        \\        return 0
        \\
        \\
        \\class Node:
        \\    kid: other.Node
        \\    other_kid: Other.Node
        \\    unimported: zz.Node
        \\    kids: list[other.Node]
        \\
        \\    def __init__(self, param: other.Node):
        \\        self.from_init = param
        \\
        \\    def make(self) -> other.Node:
        \\        return self.kid
        \\
        \\    def walk(self, arg: other.Node, raw):
        \\        local: other.Node = self.kid
        \\        self.kid.walk()
        \\        self.other_kid.walk()
        \\        self.unimported.walk()
        \\        self.from_init.walk()
        \\        arg.walk()
        \\        local.walk()
        \\        self.make().walk()
        \\        for item in self.kids:
        \\            item.walk()
        \\        if isinstance(raw, other.Node):
        \\            raw.walk()
        \\
    ;

    const nested_reports =
        \\class Outer:
        \\    class Inner:
        \\        kid: "Outer.Inner"
        \\
        \\        def walk(self):
        \\            self.kid.walk()
        \\
    ;

    try testing.expect_quiet(no_recursion, .python, quiet_foreign);
    try testing.expect_anchors(no_recursion, .python, nested_reports, &.{.{ 6, 13 }});
}

test "TIGER-1711 TIGER-1712 TIGER-1713 python deleter dataclass post_init and walrus callee" {
    const no_recursion = @import("no_recursion.zig");
    const testing = @import("../testing.zig");

    const deleter_self =
        \\class Node:
        \\    @property
        \\    def name(self):
        \\        return self._name
        \\
        \\    @name.deleter
        \\    def name(self):
        \\        del self.name
        \\
    ;

    const deleter_mutual =
        \\class Node:
        \\    @property
        \\    def name(self):
        \\        return self._name
        \\
        \\    @name.deleter
        \\    def name(self):
        \\        self.reset()
        \\
        \\    def reset(self):
        \\        del self.name
        \\
    ;

    const dataclass_post_init =
        \\from dataclasses import dataclass
        \\
        \\
        \\@dataclass
        \\class Node:
        \\    depth: int
        \\
        \\    def __post_init__(self):
        \\        self.kid = Node(self.depth - 1) if self.depth else None
        \\
    ;

    const dataclass_no_init =
        \\from dataclasses import dataclass
        \\
        \\
        \\@dataclass(init=False)
        \\class Node:
        \\    depth: int
        \\
        \\    def __post_init__(self):
        \\        self.kid = Node(self.depth - 1) if self.depth else None
        \\
    ;

    const walrus_callee =
        \\def walk(n):
        \\    return (run := walk)(n - 1)
        \\
    ;

    try testing.expect_anchors(no_recursion, .python, deleter_self, &.{.{ 8, 13 }});
    try testing.expect_anchors(no_recursion, .python, deleter_mutual, &.{ .{ 7, 5 }, .{ 10, 5 } });
    try testing.expect_anchors(no_recursion, .python, dataclass_post_init, &.{.{ 9, 20 }});
    try testing.expect_quiet(no_recursion, .python, dataclass_no_init);
    try testing.expect_anchors(no_recursion, .python, walrus_callee, &.{.{ 2, 12 }});
}
