const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion_callbacks = @import("no_recursion_callbacks.zig");
const no_recursion_python = @import("no_recursion_python.zig");
const Context = @import("../context.zig");
const PythonView = scylla.python.View;

const Search = struct {
    count: u32 = 0,
    items: [pending_max]Wanted = undefined,

    fn push(search: *Search, wanted: Wanted) void {
        assert(search.count <= pending_max);
        assert(wanted.view.node < wanted.view.node_count());

        if (search.count == pending_max) return;

        search.items[search.count] = wanted;
        search.count += 1;
    }
};

const Wanted = struct {
    is_module: bool,
    view: PythonView,
};

const contextlib_module = "contextlib";
const paren_peel_max: u32 = 32;
const pending_max: u32 = 16;
const step_max: u32 = 64;
const suppress_name = "suppress";

pub fn suppress_call_of(context: *const Context, item: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(item.kind() == .with_item);

    const expression = unwrapped(item.child_first() orelse return null);
    if (expression.kind() != .call) return null;

    const call = expression.as_call() orelse return null;
    const callee = call.callee() orelse return null;
    if (!names_suppress(context, callee)) return null;

    return expression;
}

fn names_suppress(context: *const Context, callee: PythonView) bool {
    assert(context.front.language == .python);
    assert(callee.node < callee.node_count());

    var search: Search = .{};

    search.push(.{ .is_module = false, .view = callee });

    for (0..step_max) |_| {
        if (search.count == 0) return false;

        search.count -= 1;

        const wanted = search.items[search.count];
        const view = unwrapped(wanted.view);

        switch (view.kind()) {
            .attribute => {
                if (wanted.is_module) continue;

                const position = view.token_first(.identifier) orelse continue;
                const name = context.text(view.token_at(position));
                if (!std.mem.eql(u8, name, suppress_name)) continue;

                const receiver = view.child_first() orelse continue;

                search.push(.{ .is_module = true, .view = receiver });
            },
            .name_node => {
                const named: Wanted = .{ .is_module = wanted.is_module, .view = view };
                if (name_matches(context, named, &search)) return true;
            },
            else => {},
        }
    }

    return false;
}

fn name_matches(context: *const Context, wanted: Wanted, search: *Search) bool {
    assert(context.front.language == .python);
    assert(wanted.view.kind() == .name_node);

    const expected = if (wanted.is_module) contextlib_module else suppress_name;
    const is_spelled = std.mem.eql(u8, wanted.view.text(context.source), expected);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return is_spelled,
    };

    if (semantic.reference_bound_named(wanted.view.span()) == null) return is_spelled;

    const candidates = no_recursion_python.declaration_candidates(context, semantic, wanted.view);

    for (candidates.slice()) |node| {
        const declaration = context.view(node).python;

        if (declaration.kind() == .alias) {
            if (alias_matches(context, declaration, wanted.is_module)) return true;

            continue;
        }

        if (declaration.kind() != .name_node) continue;

        const value = no_recursion_python.binding_assigned_value(declaration) orelse continue;
        if (value.node == wanted.view.node) continue;

        search.push(.{ .is_module = wanted.is_module, .view = value });
    }

    return false;
}

fn alias_matches(context: *const Context, declaration: PythonView, is_module: bool) bool {
    assert(context.front.language == .python);
    assert(declaration.kind() == .alias);

    const origin = no_recursion_callbacks.origin_of(context, declaration) orelse return false;
    if (!std.mem.eql(u8, origin.module, contextlib_module)) return false;
    if (is_module) return origin.name.len == 0;

    return std.mem.eql(u8, origin.name, suppress_name);
}

fn unwrapped(root: PythonView) PythonView {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..paren_peel_max) |_| {
        current = switch (current.kind()) {
            .named_expr => current.child_at(1) orelse break,
            .parenthesized => current.child_first() orelse break,
            else => break,
        };
    }

    return current;
}
