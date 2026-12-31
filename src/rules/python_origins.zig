const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const safety = @import("safety.zig");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const PythonView = scylla.python.View;

pub const Path = struct {
    bytes: [path_bytes_max]u8,
    start: u32,

    const empty: Path = .{ .bytes = undefined, .start = path_bytes_max };

    pub fn text(path: *const Path) []const u8 {
        assert(path.start <= path_bytes_max);

        return path.bytes[path.start..];
    }

    fn prepend(path: *Path, segment: []const u8) bool {
        assert(path.start <= path_bytes_max);

        if (segment.len == 0) return false;

        const separator: u32 = if (path.start == path_bytes_max) 0 else 1;
        if (segment.len + separator > path.start) return false;

        if (separator == 1) {
            path.start -= 1;
            path.bytes[path.start] = '.';
        }

        path.start -= @intCast(segment.len);
        @memcpy(path.bytes[path.start..][0..segment.len], segment);

        assert(path.start < path_bytes_max);

        return true;
    }
};

pub const Origin = struct {
    is_bound: bool,
    path: Path,
};

pub const Origins = struct {
    count: u32,
    items: [origins_max]Origin,

    pub fn names(origins: *const Origins, targets: []const []const u8) bool {
        assert(targets.len > 0);

        for (origins.slice()) |*origin| {
            for (targets) |target| {
                if (std.mem.eql(u8, origin.path.text(), target)) return true;
            }
        }

        return false;
    }

    pub fn slice(origins: *const Origins) []const Origin {
        assert(origins.count <= origins_max);

        return origins.items[0..origins.count];
    }

    fn push(origins: *Origins, origin: *const Origin) void {
        assert(origins.count <= origins_max);

        if (origins.count == origins_max) return;

        origins.items[origins.count] = origin.*;
        origins.count += 1;
    }
};

const Pending = struct {
    count: u32,
    items: [pending_max]Item,

    const Item = struct {
        tail: Path,
        view: PythonView,
    };

    fn push(pending: *Pending, view: PythonView, tail: *const Path) void {
        assert(pending.count <= pending_max);
        assert(view.node < view.node_count());

        if (pending.count == pending_max) return;

        pending.items[pending.count] = .{ .tail = tail.*, .view = view };
        pending.count += 1;
    }
};

const origins_max: u32 = 8;
const path_bytes_max: u32 = 128;
const pending_max: u32 = 16;
const step_max: u32 = 64;
const unwrap_max: u32 = 32;

pub fn origins_of(context: *const Context, expression: PythonView) Origins {
    assert(context.front.language == .python);
    assert(expression.node < expression.node_count());

    var origins: Origins = .{ .count = 0, .items = undefined };
    var pending: Pending = .{ .count = 0, .items = undefined };

    pending.push(expression, &.empty);

    for (0..step_max) |_| {
        if (pending.count == 0) break;

        pending.count -= 1;

        var item = pending.items[pending.count];
        const view = unwrapped(item.view);

        switch (view.kind()) {
            .attribute => {
                const receiver = view.child_first() orelse continue;
                const position = safety.no_recursion_callbacks.attribute_name(view) orelse continue;
                if (!item.tail.prepend(context.text(view.token_at(position)))) continue;

                pending.push(receiver, &item.tail);
            },
            .if_exp => {
                if (view.child_at(0)) |chosen| pending.push(chosen, &item.tail);
                if (view.child_at(2)) |other| pending.push(other, &item.tail);
            },
            .name_node => name_followed(context, view, &item.tail, .{
                .origins = &origins,
                .pending = &pending,
            }),
            else => {},
        }
    }

    return origins;
}

pub fn names_origin(
    context: *const Context,
    expression: PythonView,
    targets: []const []const u8,
) bool {
    assert(expression.span().end() <= context.source.len);
    assert(targets.len > 0);

    const origins = origins_of(context, expression);

    return origins.names(targets);
}

fn name_followed(
    context: *const Context,
    name: PythonView,
    tail: *const Path,
    search: struct { origins: *Origins, pending: *Pending },
) void {
    assert(context.front.language == .python);
    assert(name.kind() == .name_node);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return unbound_name_push(context, name, tail, search.origins),
    };

    const reference = semantic.reference_bound_named(name.span()) orelse {
        return unbound_name_push(context, name, tail, search.origins);
    };

    var candidates = safety.no_recursion_python.declaration_candidates(context, semantic, name);

    const bound: ?u32 = switch (semantic.reference_at(reference).resolution) {
        .bound => |held| held,
        else => null,
    };

    if (candidates.count == 0) candidates.push(semantic.at(bound orelse return).node);

    for (candidates.slice()) |node| {
        if (node >= context.front.node_count()) continue;

        const declaration = context.view(node).python;

        switch (declaration.kind()) {
            .alias => alias_push(context, declaration, tail, search.origins),
            .name_node => {
                const value = safety.no_recursion_python.binding_assigned_value(
                    declaration,
                ) orelse continue;

                if (value.node == name.node) continue;

                search.pending.push(value, tail);
            },
            else => {},
        }
    }
}

fn unbound_name_push(
    context: *const Context,
    name: PythonView,
    tail: *const Path,
    origins: *Origins,
) void {
    assert(name.kind() == .name_node);
    assert(name.span().end() <= context.source.len);

    var origin: Origin = .{ .is_bound = false, .path = tail.* };
    if (origin.path.prepend(name.text(context.source))) origins.push(&origin);
}

fn alias_push(
    context: *const Context,
    declaration: PythonView,
    tail: *const Path,
    origins: *Origins,
) void {
    assert(context.front.language == .python);
    assert(declaration.kind() == .alias);

    const held = safety.no_recursion_callbacks.origin_of(context, declaration) orelse return;
    var origin: Origin = .{ .is_bound = true, .path = tail.* };

    if (held.name.len > 0) {
        if (!origin.path.prepend(held.name)) return;
    }

    if (origin.path.prepend(held.module)) origins.push(&origin);
}

fn unwrapped(root: PythonView) PythonView {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..unwrap_max) |_| {
        current = switch (current.kind()) {
            .named_expr => current.child_at(1) orelse break,
            .parenthesized => current.child_first() orelse break,
            else => break,
        };
    }

    return current;
}

fn expect_origins(source: []const u8, wanted: []const []const u8) !void {
    assert(source.len > 0);
    assert(wanted.len <= source.len);

    var findings = try testing.analyze(Probe, .python, source);
    defer findings.deinit();

    for (wanted) |origin| {
        if (findings.contains(origin)) continue;

        std.debug.print("missing {s}\n", .{origin});

        return error.TestExpectedEqual;
    }

    try std.testing.expectEqual(wanted.len, findings.count());
}

test "origins follow imports, aliases, and assignments" {
    try expect_origins("import os\nos.path.split(a)\n", &.{"os.path.split"});
    try expect_origins("import os.path as p\np.split(a)\n", &.{"os.path.split"});
    try expect_origins("from os import path as p\nq = p\n(q).split(a)\n", &.{"os.path.split"});
    try expect_origins("from heapq import heappush as push\npush(a, b)\n", &.{"heapq.heappush"});
    try expect_origins("list(a)\n", &.{"list?"});
    try expect_origins("import a\nimport b\nf = a.x if c else b.y\nf()\n", &.{ "a.x", "b.y" });
}

const Probe = struct {
    pub const rule: scylla.Rule = .{
        .citations = &.{},
        .code = "TS016",
        .default_on = true,
        .description = "The probe reports the origins of each callee.",
        .explanation = "",
        .fix_title = "",
        .fixable = .never,
        .group = .stable,
        .name = "probe",
        .severity = .information,
        .summary = "Report the origins of each callee",
        .url = "",
    };

    pub fn run(context: *const Context, sink: *scylla.rule.Sink) void {
        assert(context.front.language == .python);

        var calls = context.views(.call);

        for (0..calls.remaining) |_| {
            const call = calls.next() orelse break;
            const held = call.python.as_call() orelse continue;
            const origins = origins_of(context, held.callee() orelse continue);

            for (origins.slice()) |*origin| {
                const mark = if (origin.is_bound) "" else "?";

                sink.report_formatted(call.span(), "{s}{s}", .{ origin.path.text(), mark });
            }
        }

        const beyond = calls.next();

        assert(beyond == null);
    }
};

test "origins hold each import that reaches a use" {
    try expect_origins(
        \\try:
        \\    from queue import Queue
        \\except ImportError:
        \\    from Queue import Queue
        \\
        \\def work():
        \\    return Queue()
        \\
    , &.{ "queue.Queue", "Queue.Queue" });
}

test "origins are empty for a name the file declares itself" {
    try expect_origins("def list(a):\n    return a\n\nlist(b)\n", &.{});
    try expect_origins("def work(list):\n    return list(b)\n", &.{});
    try expect_origins("from .queue import Queue\nQueue()\n", &.{});
}
