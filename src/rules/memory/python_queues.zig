const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const python_origins = @import("../python_origins.zig");
const Context = @import("../context.zig");
const Origins = python_origins.Origins;
const PythonView = scylla.python.View;
const View = scylla.View;

const Pending = struct {
    count: u32 = 0,
    items: [pending_max]PythonView = undefined,

    fn push(pending: *Pending, view: PythonView) void {
        assert(pending.count <= pending_max);
        assert(view.node < view.node_count());

        if (pending.count == pending_max) return;

        pending.items[pending.count] = view;
        pending.count += 1;
    }
};

const factory_module = "multiprocessing";
const factory_names = [_][]const u8{ "Manager", "SyncManager", "get_context" };
const module_legacy = "Queue";
const pending_max: u32 = 16;
const self_names = [_][]const u8{ "cls", "self" };
const step_max: u32 = 32;

pub fn queue_name_of(
    context: *const Context,
    callee: PythonView,
    options: *const struct { modules: []const []const u8, names: []const []const u8 },
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(callee.node < callee.node_count());

    const origins = python_origins.origins_of(context, callee);

    if (imported_name(&origins, &.{
        .modules = options.modules,
        .names = options.names,
    })) |name| return name;

    const held = callee.unwrap_parenthesized();
    if (held.kind() != .attribute) return null;

    const position = safety.no_recursion_callbacks.attribute_name(held) orelse return null;
    const name = listed(options.names, context.text(held.token_at(position))) orelse return null;
    const receiver = held.child_first() orelse return null;

    return if (makes_queues(context, receiver)) name else null;
}

pub fn self_attribute_name(context: *const Context, view: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(view.index() < view.node_count());

    if (view.kind() != .attribute) return null;

    const receiver = (view.child_first() orelse return null).unwrap_parenthesized();
    if (receiver.kind() != .name_node) return null;
    if (!scan.word_in(&self_names, receiver.text(context.source))) return null;

    const position = safety.no_recursion_callbacks.attribute_name(view) orelse return null;

    return context.text(view.token_at(position));
}

pub fn self_attribute_value(
    context: *const Context,
    assign: scylla.python.Assign,
    attribute: []const u8,
) ?PythonView {
    assert(assign.targets().remaining > 0);
    assert(attribute.len > 0);

    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        const target = (targets.next() orelse return null).unwrap_parenthesized();

        switch (target.kind()) {
            .attribute => {
                const found = self_attribute_name(context, target) orelse continue;
                if (std.mem.eql(u8, found, attribute)) return assign.value();
            },
            .list, .tuple => {
                var items = target.children();

                for (0..items.remaining) |_| {
                    const item = items.next() orelse break;
                    const found = self_attribute_name(context, item) orelse continue;
                    if (!std.mem.eql(u8, found, attribute)) continue;
                    return safety.no_recursion_python.target_assigned_value(item);
                }
            },
            else => {},
        }
    }

    return null;
}

fn imported_name(
    origins: *const Origins,
    options: *const struct { modules: []const []const u8, names: []const []const u8 },
) ?[]const u8 {
    assert(options.modules.len > 0);
    assert(options.names.len > 0);

    var found: ?[]const u8 = null;

    for (origins.slice()) |*origin| {
        if (!origin.is_bound) return null;

        const path = origin.path.text();
        const root, _ = std.mem.cutScalar(u8, path, '.') orelse return null;
        const leaf = path[std.mem.findScalarLast(u8, path, '.').? + 1 ..];
        const name = listed(options.names, leaf) orelse return null;
        const is_modern = scan.word_listed(options.modules, root);
        const is_known = is_modern or std.mem.eql(u8, root, module_legacy);

        if (!is_known) return null;
        if (is_modern) found = name;
    }

    return found;
}

fn listed(names: []const []const u8, text: []const u8) ?[]const u8 {
    assert(names.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (names) |name| {
        if (std.mem.eql(u8, name, text)) return name;
    }

    return null;
}

fn makes_queues(context: *const Context, receiver: PythonView) bool {
    assert(context.front.language == .python);
    assert(receiver.node < receiver.node_count());

    var pending: Pending = .{};

    pending.push(receiver);

    for (0..step_max) |_| {
        if (pending.count == 0) return false;

        pending.count -= 1;

        const view = pending.items[pending.count].unwrap_parenthesized();

        switch (view.kind()) {
            .attribute => attribute_values_push(context, view, &pending),
            .call => {
                const call = view.as_call() orelse continue;
                const callee = call.callee() orelse continue;
                if (names_a_factory(context, callee)) return true;

                if (factory_receiver(context, callee)) |held| pending.push(held);
            },
            .name_node => name_values_push(context, view, &pending),
            .named_expr => if (view.child_at(1)) |value| pending.push(value),
            else => {},
        }
    }

    return false;
}

fn names_a_factory(context: *const Context, callee: PythonView) bool {
    assert(context.front.language == .python);
    assert(callee.node < callee.node_count());

    const origins = python_origins.origins_of(context, callee);

    for (origins.slice()) |*origin| {
        if (!origin.is_bound) continue;

        const path = origin.path.text();
        const root, _ = std.mem.cutScalar(u8, path, '.') orelse continue;
        if (!std.mem.eql(u8, root, factory_module)) continue;

        const leaf = path[std.mem.findScalarLast(u8, path, '.').? + 1 ..];
        if (scan.word_in(&factory_names, leaf)) return true;
    }

    return false;
}

fn factory_receiver(context: *const Context, callee: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(callee.node < callee.node_count());

    const held = callee.unwrap_parenthesized();
    if (held.kind() != .attribute) return null;

    const position = safety.no_recursion_callbacks.attribute_name(held) orelse return null;
    if (!scan.word_in(&factory_names, context.text(held.token_at(position)))) return null;
    return held.child_first();
}

fn name_values_push(context: *const Context, name: PythonView, pending: *Pending) void {
    assert(context.front.language == .python);
    assert(name.kind() == .name_node);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return,
    };

    const candidates = safety.no_recursion_python.declaration_candidates(context, semantic, name);

    for (candidates.slice()) |node| {
        const declaration = context.view(node).python;
        if (declaration.kind() != .name_node) continue;

        if (safety.no_recursion_python.binding_assigned_value(declaration)) |value| {
            pending.push(value);
        } else {
            const item = declaration.parent() orelse continue;
            if (item.kind() != .with_item) continue;

            const entered = item.child_first() orelse continue;
            if (entered.index() != declaration.index()) pending.push(entered);
        }
    }
}

fn attribute_values_push(context: *const Context, attribute: PythonView, pending: *Pending) void {
    assert(context.front.language == .python);
    assert(attribute.kind() == .attribute);

    const name = self_attribute_name(context, attribute) orelse return;
    const reader: View = .{ .python = attribute };
    const class = reader.ancestor_of(.@"struct") orelse return;
    var spelled = context.identifiers(name, class.span());
    var pushed: u32 = class.index();

    for (0..spelled.rows.len) |_| {
        const token = context.tokens[spelled.next() orelse return];
        const declaration = context.front.enclosing(.declaration, token.offset) orelse continue;
        if (declaration.index() <= pushed) continue;

        pushed = declaration.index();

        const owner = declaration.ancestor_of(.@"struct") orelse continue;
        if (owner.index() != class.index()) continue;

        const assign = declaration.python.as_assign() orelse continue;
        if (self_attribute_value(context, assign, name)) |value| pending.push(value);
    }
}
