const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Category = scylla.View.Category;
const Chains = @import("chains.zig");
const Front = scylla.Front;
const JavascriptView = scylla.javascript.View;
const NamePostings = @import("name_postings.zig");
const View = scylla.View;

anywhere: Chains,
assigned: NamePostings,
front: ?*const Front,
module: Chains,
owner: Chains,
parent: Chains,

const NamedNodes = @This();

pub const Nodes = struct {
    candidates: Chains.Candidates,
    front: *const Front,
    query: Query,

    pub fn next(nodes: *Nodes) ?View {
        assert(nodes.query.name.len > 0);
        assert(nodes.candidates.remaining <= nodes.front.node_count());

        for (0..nodes.candidates.remaining) |_| {
            const node = nodes.candidates.next() orelse return null;
            const view = nodes.front.view(node).?;
            if (nodes.query.matches(nodes.front, view)) return view;
        }

        return null;
    }
};

const Owners = struct {
    from: ?View,
    owner: ?View,

    const empty: Owners = .{ .from = null, .owner = null };

    fn of(owners: *Owners, view: View) View {
        assert(view == .javascript or view == .python);
        assert(view.index() > 0);

        var current = view.parent().?;
        var step_count: u32 = 0;

        for (0..view.index()) |_| {
            if (!passes_ownership(current)) break;
            if (owners.passes(current)) return owners.owner.?;

            current = current.parent() orelse break;
            step_count += 1;
        }

        assert(current.index() < view.index());

        if (step_count <= owner_step_count_max) return current;
        if (view.token_start() == view.token_end()) return current;

        owners.* = .{ .from = view, .owner = current };

        return current;
    }

    fn passes(owners: *const Owners, view: View) bool {
        assert(passes_ownership(view));

        const from = owners.from orelse return false;
        if (view.index() >= from.index()) return false;
        if (view.index() <= owners.owner.?.index()) return false;
        return view.token_end() >= from.token_end();
    }
};

pub const Place = union(enum) {
    anywhere,
    module,
    owner: u32,
    parent: u32,

    fn node(place: Place) u32 {
        const held = switch (place) {
            .anywhere, .module => place_none,
            .owner, .parent => |found| found,
        };

        if (held == place_none) assert(place == .anywhere or place == .module);

        return held;
    }
};

pub const Query = struct {
    category: Category,
    name: []const u8,
    place: Place = .anywhere,
    spelling: Spelling = .exact,

    fn matches(query: *const Query, front: *const Front, view: View) bool {
        assert(query.name.len > 0);
        assert(view.index() < front.node_count());

        if (view.category() != query.category) return false;

        switch (query.place) {
            .anywhere, .module => {},
            .owner => |wanted| if (owner_of(view).index() != wanted) return false,
            .parent => |wanted| if (view.parent().?.index() != wanted) return false,
        }

        const name = name_of(front, view) orelse return false;

        return switch (query.spelling) {
            .exact => std.mem.eql(u8, name, query.name),
            .unquoted => std.mem.eql(u8, unquoted(name), unquoted(query.name)),
        };
    }

    fn slot(query: *const Query) u32 {
        assert(query.name.len > 0);

        const node = query.place.node();
        var hasher: std.hash.Fnv1a_32 = .init();

        hasher.update(unquoted(query.name));
        hasher.update(std.mem.asBytes(&node));
        hasher.update(&.{@backingInt(query.category)});

        const held = hasher.final() % Chains.head_count;

        assert(held < Chains.head_count);

        return held;
    }
};

pub const Spelling = enum {
    exact,
    unquoted,
};

const categories = [_]Category{ .declaration, .function, .parameters, .@"struct" };
const owner_step_count_max: u32 = 16;
const place_none: u32 = std.math.maxInt(u32);

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!NamedNodes {
    assert(node_count_max > 0);
    assert(node_count_max < place_none);

    var anywhere: Chains = try .init(gpa, node_count_max);
    errdefer anywhere.deinit(gpa);

    var assigned: NamePostings = try .init(gpa, node_count_max);
    errdefer assigned.deinit(gpa);

    var module: Chains = try .init(gpa, node_count_max);
    errdefer module.deinit(gpa);

    var owner: Chains = try .init(gpa, node_count_max);
    errdefer owner.deinit(gpa);

    return .{
        .anywhere = anywhere,
        .assigned = assigned,
        .front = null,
        .module = module,
        .owner = owner,
        .parent = try .init(gpa, node_count_max),
    };
}

pub fn deinit(named: *NamedNodes, gpa: std.mem.Allocator) void {
    assert(named.anywhere.links.len == named.parent.links.len);
    assert(named.module.links.len == named.owner.links.len);

    named.parent.deinit(gpa);
    named.owner.deinit(gpa);
    named.module.deinit(gpa);
    named.assigned.deinit(gpa);
    named.anywhere.deinit(gpa);
    named.* = undefined;
}

pub fn reset(named: *NamedNodes) void {
    named.front = null;

    assert(named.anywhere.links.len > 0);
}

pub fn ensure(named: *NamedNodes, front: *const Front) void {
    assert(front.node_count() <= named.anywhere.links.len);

    if (named.front) |held| {
        assert(held == front);

        return;
    }

    for ([_]*Chains{
        &named.anywhere,
        &named.module,
        &named.owner,
        &named.parent,
    }) |chains| chains.clear(front.node_count());

    var remaining: [categories.len]usize = undefined;

    for (categories, &remaining) |category, *count| {
        const named_category = category != .parameters or front.language == .zig;

        count.* = if (named_category) front.nodes_of(category).len else 0;
    }

    var owners: Owners = .empty;

    for (0..front.node_count()) |_| {
        const node = node_last(front, &remaining) orelse break;

        named.link(front, &owners, node);
    }

    named.assigned.clear();

    for (front.nodes_of(.assignment)) |node| {
        const name = assigned_name_of(front, front.view(node).?) orelse continue;

        named.assigned.push(name, node);
    }

    named.assigned.settle();
    named.front = front;
}

fn node_last(front: *const Front, remaining: *[categories.len]usize) ?u32 {
    var found: ?u32 = null;
    var taken: usize = 0;

    for (categories, remaining, 0..) |category, count, position| {
        assert(count <= front.nodes_of(category).len);

        if (count == 0) continue;

        const node = front.nodes_of(category)[count - 1];

        if (found) |held| {
            assert(held != node);

            if (held > node) continue;
        }

        found = node;
        taken = position;
    }

    const node = found orelse return null;

    remaining[taken] -= 1;

    assert(node < front.node_count());

    return node;
}

fn link(named: *NamedNodes, front: *const Front, owners: *Owners, node: u32) void {
    assert(named.front == null);
    assert(node < front.node_count());

    const view = front.view(node).?;
    const above = view.parent() orelse return;
    var query: Query = .{
        .category = view.category(),
        .name = name_of(front, view) orelse return,
    };

    named.anywhere.link(.{ .index = node, .slot = query.slot() });

    query.place = .{ .parent = above.index() };

    named.parent.link(.{ .index = node, .slot = query.slot() });

    switch (view) {
        .javascript, .python => {},
        .go, .odin, .rust, .zig => return,
    }

    const owner = owners.of(view);

    query.place = .{ .owner = owner.index() };

    named.owner.link(.{ .index = node, .slot = query.slot() });

    if (view != .python) return;
    if (is_function_or_nested(owner)) return;

    query.place = .module;

    named.module.link(.{ .index = node, .slot = query.slot() });
}

pub fn first(named: *const NamedNodes, query: *const Query) ?View {
    assert(named.front != null);
    assert(query.name.len > 0);

    var found = named.nodes_of(query);

    return found.next();
}

pub fn nodes_of(named: *const NamedNodes, query: *const Query) Nodes {
    const front = named.front.?;

    assert(front.node_count() > 0);
    assert(query.name.len > 0);

    const chains = switch (query.place) {
        .anywhere => &named.anywhere,
        .module => &named.module,
        .owner => &named.owner,
        .parent => &named.parent,
    };

    switch (query.place) {
        .anywhere, .parent => {},
        .module => assert(front.language == .python),
        .owner => assert(switch (front.language) {
            .javascript, .python, .typescript => true,
            .css, .go, .markup, .odin, .rust, .zig => false,
        }),
    }

    return .{
        .candidates = chains.candidates(query.slot()),
        .front = front,
        .query = query.*,
    };
}

pub fn assignments_of(
    named: *const NamedNodes,
    name: []const u8,
    range: NamePostings.Range,
) NamePostings.Positions {
    assert(name.len > 0);
    assert(range.first <= range.limit);
    assert(named.front.?.language == .zig);

    return named.assigned.of(name, range);
}

fn assigned_name_of(front: *const Front, view: View) ?[]const u8 {
    assert(view.category() == .assignment);
    assert(view.index() < front.node_count());

    if (view != .zig) return null;

    const target = view.zig.child_first() orelse return null;
    const token = front.tokens()[target.token_start()];
    if (token.kind != .identifier) return null;

    return token.text(front.source);
}

fn unquoted(name: []const u8) []const u8 {
    assert(name.len > 0);

    const quoted = std.mem.cutPrefix(u8, name, "@") orelse name;
    if (quoted.len < 3) return name;

    return switch (quoted[0]) {
        '"', '\'' => if (quoted[quoted.len - 1] == quoted[0]) quoted[1 .. quoted.len - 1] else name,
        else => name,
    };
}

fn owner_of(view: View) View {
    assert(view == .javascript or view == .python);
    assert(view.index() > 0);

    var current = view.parent().?;

    for (0..view.index()) |_| {
        if (!passes_ownership(current)) break;

        current = current.parent() orelse break;
    }

    assert(current.index() < view.index());

    return current;
}

fn passes_ownership(above: View) bool {
    assert(above.index() < above.node_count());

    if (above == .python) {
        return switch (above.category()) {
            .function, .lambda, .@"struct" => false,
            else => true,
        };
    }

    return switch (above.javascript.kind()) {
        .ambient_declaration, .export_statement => true,
        else => false,
    };
}

fn is_function_or_nested(owner: View) bool {
    assert(owner == .python);

    var current = owner;

    for (0..owner.index() + 1) |_| {
        if (current.category() == .function) return true;

        current = current.parent() orelse return false;
    }

    return false;
}

fn name_of(front: *const Front, view: View) ?[]const u8 {
    assert(view.index() < front.node_count());

    if (view == .javascript) {
        if (signature_string_of(view.javascript)) |string| return string.text(front.source);
    }

    const position = name_token_of(view) orelse return null;
    const name = front.tokens()[position].text(front.source);

    assert(name.len > 0);

    return name;
}

fn signature_string_of(view: JavascriptView) ?JavascriptView {
    assert(view.index() < view.node_count());

    switch (view.kind()) {
        .abstract_method_signature, .method_signature => {},
        else => return null,
    }

    var children = view.children();

    for (0..view.node_count()) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => {},
            .string_node => return child,
            else => return null,
        }
    }

    return null;
}

fn name_token_of(view: View) ?u32 {
    assert(view.index() < view.node_count());

    switch (view.category()) {
        .declaration => {
            if (view.as_declaration()) |declaration| return declaration.name_token();
            if (view.as_field()) |field| return field.name_token();
            return alias_name_token_of(view);
        },
        .function, .parameters => {
            const function = view.as_function() orelse return null;
            return function.name_token();
        },
        .@"struct" => {
            const container = view.as_container() orelse return null;
            return container.name_token();
        },
        else => unreachable,
    }
}

fn alias_name_token_of(view: View) ?u32 {
    assert(view.category() == .declaration);
    assert(view.as_field() == null);

    switch (view) {
        .go, .odin, .zig => return null,
        .javascript => |held| {
            if (held.kind() != .type_alias_declaration) return null;

            const name = held.child_first_of(.type_identifier) orelse return null;
            return name.token_start();
        },
        .python => |held| {
            if (held.kind() != .type_alias) return null;

            const name = held.child_first_of(.name_node) orelse return null;
            return name.token_start();
        },
        .rust => |held| {
            if (held.kind() != .item_type) return null;

            const name = held.child_first_of(.ident) orelse return null;
            return name.token_start();
        },
    }
}
