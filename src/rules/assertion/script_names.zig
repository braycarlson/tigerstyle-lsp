const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const member_index = @import("member_index.zig");
const scan = scylla.scan;
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const JavascriptView = scylla.javascript.View;

pub const Query = struct {
    name: []const u8,
    site: JavascriptView,
    wanted: Wanted,
};

pub const Wanted = enum {
    namespace,
    type,
    type_parameter,
};

pub const Declared = union(enum) {
    absent,
    node: Found,
    unindexed,

    pub const Found = struct {
        binding: u32,
        node: u32,
    };
};

const ancestor_count_max: u32 = 64;
const scope_depth_max: u32 = 64;
const shared_name_max: u32 = 16;

pub fn binds(context: *const Context, query: *const Query, node: u32) ?bool {
    assert(node < context.front.node_count());
    assert(query.name.len > 0);

    const found = switch (declared(context, query)) {
        .absent => return false,
        .node => |found| found,
        .unindexed => return null,
    };

    if (found.node == node) return true;

    const bindings = context.front.bindings();
    var bound = found.binding;

    for (0..shared_name_max) |_| {
        bound = bindings.binding_older(
            bound,
            &.{ .name = query.name, .source = context.source },
        ) orelse return false;

        const row = bindings.at(bound);
        if (row.node == node) return is_wanted(context, &row, query.wanted);
    }

    return false;
}

pub fn referenced(context: *const Context, query: *const Query) Declared {
    assert(query.name.len > 0);
    assert(query.site.node < query.site.node_count());

    const dot = std.mem.findScalar(u8, query.name, '.') orelse return declared(context, query);
    const outermost = scan.trim_ascii(query.name[0..dot]);
    if (outermost.len == 0) return .unindexed;

    const qualifier: Query = .{ .name = outermost, .site = query.site, .wanted = .namespace };

    return switch (declared(context, &qualifier)) {
        .absent => .absent,
        .node, .unindexed => .unindexed,
    };
}

pub fn declared(context: *const Context, query: *const Query) Declared {
    assert(query.name.len > 0);
    assert(query.site.node < query.site.node_count());

    const bindings = context.front.bindings();
    if (bindings == .empty) return .unindexed;

    const start = scope_around(context, query.site) orelse return .unindexed;
    var scopes = bindings.scopes_from(start);

    for (0..scope_depth_max) |_| {
        const scope = scopes.next() orelse return .absent;
        if (declared_in(context, query, scope)) |found| return .{ .node = found };
    }

    return .unindexed;
}

fn scope_around(context: *const Context, site: JavascriptView) ?u32 {
    assert(context.front.bindings() != .empty);
    assert(site.node < site.node_count());

    var current = site;

    for (0..ancestor_count_max) |_| {
        if (member_index.scope_opened_by(context.front, current.node)) |scope| return scope;

        current = current.parent() orelse return null;
    }

    return null;
}

fn declared_in(context: *const Context, query: *const Query, scope: u32) ?Declared.Found {
    const bindings = context.front.bindings();

    assert(query.name.len > 0);
    assert(scope < bindings.scope_count());

    var bound = bindings.binding_newest(
        scope,
        &.{ .name = query.name, .source = context.source },
    ) orelse return null;

    for (0..shared_name_max) |_| {
        const row = bindings.at(bound);
        if (is_wanted(context, &row, query.wanted)) return .{ .binding = bound, .node = row.node };

        bound = bindings.binding_older(
            bound,
            &.{ .name = query.name, .source = context.source },
        ) orelse return null;
    }

    return null;
}

fn is_wanted(context: *const Context, row: *const Bindings.Binding, wanted: Wanted) bool {
    assert(row.name.length > 0);
    assert(row.node < context.front.node_count());

    const held = context.view(row.node);
    if (held != .javascript) return false;

    return switch (wanted) {
        .namespace => row.class == .other,
        .type => row.class == .type,
        .type_parameter => held.javascript.kind() == .type_parameter,
    };
}
