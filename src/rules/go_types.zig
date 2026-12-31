const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_standard = @import("go_standard.zig");
const support = @import("support.zig");
const Context = @import("context.zig");
const GoView = scylla.go.View;
const Resolution = scylla.Front.Bindings.Resolution;

pub const Type = struct {
    head: Head,
    pointer_count: u32,

    pub fn of(head: *const Head) Type {
        const held: Type = .{ .head = head.*, .pointer_count = 0 };

        assert(std.meta.activeTag(held.head) == std.meta.activeTag(head.*));

        return held;
    }
};

pub const Head = union(enum) {
    declared: GoView,
    elements: GoView,
    imported: Imported,
    parameter,
    predeclared: []const u8,
    shape: GoView,
    standard: Standard,
    unresolved: []const u8,
};

pub const Imported = struct {
    name: []const u8,
    path: []const u8,
};

pub const Lists = struct {
    parameters: ?GoView,
    receiver: ?GoView,
    results: ?GoView,
};

pub const Member = struct {
    found: union(enum) { field: GoView, method: GoView, standard: Type },
    is_behind_a_pointer: bool,
};

pub const Standard = struct {
    holder: []const u8,
    name: []const u8,
    path: []const u8,
};

const Embedding = struct {
    count: u32,
    depth_end: u32,
    holders: [embedding_count_max]Type,
    is_behind_a_pointer: [embedding_count_max]bool,
    is_open: bool,
    position: u32,

    fn next(embedding: *Embedding) ?Type {
        assert(embedding.position <= embedding.depth_end);
        assert(embedding.depth_end <= embedding.count);

        if (embedding.position == embedding.depth_end) {
            if (embedding.is_open) return null;

            embedding.depth_end = embedding.count;
        }

        if (embedding.position == embedding.count) return null;

        embedding.position += 1;

        return embedding.holders[embedding.position - 1];
    }

    fn of(held: *const Type) Embedding {
        assert(held.pointer_count <= spelling_depth_max);

        var embedding: Embedding = .{
            .count = 1,
            .depth_end = 1,
            .holders = undefined,
            .is_behind_a_pointer = undefined,
            .is_open = false,
            .position = 0,
        };

        embedding.holders[0] = held.*;
        embedding.is_behind_a_pointer[0] = held.pointer_count > 0;

        return embedding;
    }

    fn push(embedding: *Embedding, held: *const Type) void {
        assert(embedding.position > 0);
        assert(embedding.count <= embedding_count_max);

        if (embedding.count == embedding_count_max) {
            embedding.is_open = true;

            return;
        }

        const is_inherited = embedding.is_behind_a_pointer[embedding.position - 1];

        embedding.holders[embedding.count] = held.*;
        embedding.is_behind_a_pointer[embedding.count] = is_inherited or held.pointer_count > 0;
        embedding.count += 1;
    }

    fn push_fields(embedding: *Embedding, context: *const Context, holder: GoView) void {
        assert(embedding.count > 0);
        assert(holder.kind() == .interface_type or holder.kind() == .struct_type);

        const list = holder.child_first() orelse return;
        var fields = list.children();

        for (0..fields.remaining) |_| {
            const field = (fields.next() orelse return).as_field() orelse continue;
            if (field.names().remaining > 0) continue;

            const embedded = field.type_of() orelse continue;

            if (spelled(context, embedded)) |held| {
                embedding.push(&held);
            } else {
                embedding.is_open = true;
            }
        }
    }

    fn shape_of(embedding: *Embedding, context: *const Context, holder: *const Type) ?GoView {
        assert(embedding.count > 0);
        assert(holder.pointer_count <= spelling_depth_max);

        const inner = pointed_at(context, holder) orelse {
            embedding.is_open = true;

            return null;
        };

        const shape = shaped(&inner) orelse {
            if (inner.head != .predeclared) embedding.is_open = true;

            return null;
        };

        return switch (shape.kind()) {
            .interface_type, .struct_type => shape,
            else => null,
        };
    }
};

const Named = union(enum) {
    alias: GoView,
    head: Head,
};

const alias_depth_max: u32 = 16;
const embedding_count_max: u32 = 32;
const name_node_depth_max: u32 = 4;
const standard_key_bytes_max: u32 = 128;
pub const spelling_depth_max: u32 = 64;

pub fn array_length(array: GoView) ?GoView {
    assert(array.kind() == .array_type);
    assert(array.index() > 0);

    const length = array.child_first() orelse return null;
    const element = array.children().last() orelse return null;

    return if (length.index() == element.index()) null else length;
}

pub fn binding_of(context: *const Context, name: GoView) ?u32 {
    assert(name.kind() == .ident);
    assert(context.front.language == .go);

    return switch (resolution_of(context, name) orelse return null) {
        .bound => |binding| binding,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

pub fn element_of(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const inner = pointed_at(context, held) orelse return null;

    return switch (inner.head) {
        .elements => |element| spelled(context, element),
        .predeclared => |name| if (std.mem.eql(u8, name, "string"))
            .of(&.{ .predeclared = "byte" })
        else
            null,
        .shape => |shape| switch (shape.kind()) {
            .array_type, .map_type => spelled(context, shape.children().last() orelse return null),
            .func_type => held.*,
            else => null,
        },
        .declared, .imported, .parameter, .standard, .unresolved => null,
    };
}

pub fn embedded_name(node: GoView) ?GoView {
    assert(node.index() > 0);

    var current = node;

    for (0..name_node_depth_max) |_| {
        switch (current.kind()) {
            .ident => return current,
            .index_expr, .index_list_expr, .paren_expr, .star_expr => {
                current = current.child_first() orelse return null;
            },
            .selector_expr => return current.children_of(.ident).last(),
            else => return null,
        }
    }

    return null;
}

pub fn field_type_at(list: GoView, index: u32) ?GoView {
    assert(list.kind() == .field_list);

    var fields = list.children();
    var passed: u32 = 0;

    for (0..fields.remaining) |_| {
        const field = (fields.next() orelse return null).as_field() orelse continue;

        passed += @max(field.names().remaining, 1);

        if (index < passed) return field.type_of();
    }

    return null;
}

pub fn import_path(context: *const Context, name: GoView) ?[]const u8 {
    assert(name.kind() == .ident);
    assert(context.front.language == .go);

    const binding = binding_of(context, name) orelse return null;
    if (context.front.bindings().at(binding).class != .import) return null;

    const fact = context.named_import_of(binding) orelse return null;

    return context.span_text(fact.specifier);
}

pub fn imported_by(context: *const Context, selector: GoView) ?Imported {
    assert(selector.kind() == .selector_expr);

    const module = selector.child_first() orelse return null;
    if (module.kind() != .ident) return null;

    const member = selector.children_of(.ident).last() orelse return null;
    const path = import_path(context, module) orelse return null;

    assert(member.index() > module.index());

    return .{ .name = member.text(context.source), .path = path };
}

pub fn imported_from(context: *const Context, held: *const Type, path: []const u8) ?Imported {
    assert(path.len > 0);
    assert(held.pointer_count <= spelling_depth_max);

    if (held.pointer_count > 1) return null;

    return switch (held.head) {
        .imported => |imported| if (std.mem.eql(u8, imported.path, path)) imported else null,
        .unresolved => |name| if (imports_by_dot(context, path))
            .{ .name = name, .path = path }
        else
            null,
        .declared, .elements, .parameter, .predeclared, .shape, .standard => null,
    };
}

pub fn imports_by_dot(context: *const Context, path: []const u8) bool {
    assert(path.len > 0);
    assert(context.front.language == .go);

    var imports = context.facts_named(".");

    for (0..context.front.facts().len) |_| {
        const fact = imports.next() orelse return false;
        if (fact.kind != .import_named) continue;
        if (std.mem.eql(u8, context.span_text(fact.specifier), path)) return true;
    }

    return false;
}

pub fn is_package_level(specification: GoView) bool {
    assert(specification.kind() == .type_spec);

    const declaration = specification.parent() orelse return false;
    const holder = declaration.parent() orelse return false;

    return holder.kind() == .file;
}

pub fn key_of(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const inner = pointed_at(context, held) orelse return null;

    return switch (inner.head) {
        .elements => .of(&.{ .predeclared = "int" }),
        .predeclared => |name| if (std.mem.eql(u8, name, "string"))
            .of(&.{ .predeclared = "int" })
        else
            held.*,
        .shape => |shape| switch (shape.kind()) {
            .array_type => .of(&.{ .predeclared = "int" }),
            .chan_type, .map_type => spelled(context, shape.child_first() orelse return null),
            .func_type => yielded(context, shape, 0),
            else => null,
        },
        .declared, .imported, .parameter, .standard, .unresolved => null,
    };
}

pub fn lists_of(signature: GoView) Lists {
    assert(signature.kind() == .func_type);

    var children = signature.children();
    var lists: Lists = .{ .parameters = null, .receiver = null, .results = null };

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .field_list => {
                if (child.token_first(.bracket_open) == child.token_start()) continue;

                if (lists.parameters == null) {
                    lists.parameters = child;
                } else {
                    lists.results = child;
                }
            },
            .ident => {
                lists.receiver = lists.parameters;
                lists.parameters = null;
            },
            else => {},
        }
    }

    if (lists.results) |results| assert(results.index() > lists.parameters.?.index());

    return lists;
}

pub fn member_named(context: *const Context, holder: GoView, name: []const u8) ?GoView {
    assert(name.len > 0);
    assert(holder.kind() == .interface_type or holder.kind() == .struct_type);

    var tokens = context.identifiers(name, holder.span());

    for (0..context.tokens.len) |_| {
        const token = tokens.next() orelse return null;
        const node = context.node_from(context.tokens[token].offset);
        const field = field_at(context.front.view(node).?.go) orelse continue;
        const list = field.parent() orelse continue;
        const above = list.parent() orelse continue;

        if (above.index() != holder.index()) continue;
        if (declares(context, field, name)) return field;
    }

    return null;
}

pub fn member_of(context: *const Context, held: *const Type, name: []const u8) ?Type {
    assert(name.len > 0);
    assert(context.front.language == .go);

    const member = member_selected(context, held, name) orelse return null;

    return switch (member.found) {
        .field => |field| spelled(context, field.as_field().?.type_of() orelse return null),
        .method => |signature| .of(&.{ .shape = signature }),
        .standard => |standard| standard,
    };
}

pub fn member_selected(context: *const Context, held: *const Type, name: []const u8) ?Member {
    assert(name.len > 0);
    assert(context.front.language == .go);

    var embedding: Embedding = .of(held);

    for (0..embedding_count_max) |_| {
        const holder = embedding.next() orelse return null;
        const is_behind_a_pointer = embedding.is_behind_a_pointer[embedding.position - 1];

        if (method_of(context, &holder, name)) |signature| return .{
            .found = .{ .method = signature },
            .is_behind_a_pointer = is_behind_a_pointer,
        };

        if (standard_member_of(&holder, name)) |standard| return .{
            .found = .{ .standard = standard },
            .is_behind_a_pointer = is_behind_a_pointer,
        };

        const shape = embedding.shape_of(context, &holder) orelse continue;

        if (member_named(context, shape, name)) |field| return .{
            .found = .{ .field = field },
            .is_behind_a_pointer = is_behind_a_pointer,
        };

        embedding.push_fields(context, shape);
    }

    return null;
}

pub fn names_a_type(context: *const Context, node: GoView) bool {
    assert(context.front.language == .go);
    assert(node.index() < context.front.node_count());

    const named = switch (node.kind()) {
        .array_type,
        .chan_type,
        .func_type,
        .interface_type,
        .map_type,
        .struct_type,
        => return true,
        else => embedded_name(node) orelse return false,
    };

    return switch (resolution_of(context, named) orelse return false) {
        .bound => |binding| context.front.bindings().at(binding).class == .type,
        .builtin => support.is_primitive_type(context, named.text(context.source)),
        .external, .maybe, .unresolved => false,
    };
}

pub fn pointed_at(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const plain = underlying(context, held) orelse return null;
    if (plain.pointer_count == 0) return plain;
    if (plain.pointer_count > 1) return null;

    const inner = underlying(context, &.of(&plain.head)) orelse return null;

    return if (inner.pointer_count == 0) inner else null;
}

pub fn pointee_of(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const plain = underlying(context, held) orelse return null;
    if (plain.pointer_count == 0) return null;
    return .{ .head = plain.head, .pointer_count = plain.pointer_count - 1 };
}

pub fn provider_of(
    context: *const Context,
    held: *const Type,
    member: *const Imported,
) ?Imported {
    assert(member.name.len > 0);
    assert(member.path.len > 0);

    var embedding: Embedding = .of(held);

    for (0..embedding_count_max) |_| {
        const holder = embedding.next() orelse return null;

        if (imported_from(context, &holder, member.path)) |imported| return imported;
        if (method_of(context, &holder, member.name) != null) return null;

        const shape = embedding.shape_of(context, &holder) orelse continue;

        if (member_named(context, shape, member.name) != null) return null;

        embedding.push_fields(context, shape);
    }

    return null;
}

pub fn received_of(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const plain = underlying(context, held) orelse return null;
    const shape = shaped(&plain) orelse return null;
    if (shape.kind() != .chan_type) return null;
    return spelled(context, shape.child_first() orelse return null);
}

pub fn resolution_of(context: *const Context, name: GoView) ?Resolution {
    assert(name.kind() == .ident);
    assert(context.front.language == .go);

    const reference = context.reference_at(name.span().offset) orelse return null;

    return context.front.bindings().reference_at(reference).resolution;
}

pub fn result_of(context: *const Context, held: *const Type, index: u32) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const plain = underlying(context, held) orelse return null;

    if (plain.head == .standard) {
        if (index > 0) return null;
        return standard_type(&plain.head.standard, "()");
    }

    const shape = shaped(&plain) orelse return null;
    if (shape.kind() != .func_type) return null;

    const results = lists_of(shape).results orelse return null;

    return spelled(context, field_type_at(results, index) orelse return null);
}

pub fn shaped(held: *const Type) ?GoView {
    assert(held.pointer_count <= spelling_depth_max);

    if (held.pointer_count > 0) return null;

    return switch (held.head) {
        .shape => |shape| shape,
        .declared,
        .elements,
        .imported,
        .parameter,
        .predeclared,
        .standard,
        .unresolved,
        => null,
    };
}

pub fn sliced_of(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const inner = pointed_at(context, held) orelse return null;
    const shape = shaped(&inner) orelse return held.*;
    if (shape.kind() != .array_type) return null;
    if (array_length(shape) == null) return held.*;
    return .of(&.{ .elements = shape.children().last() orelse return null });
}

pub fn spelled(context: *const Context, node: GoView) ?Type {
    assert(context.front.language == .go);
    assert(node.index() < context.front.node_count());

    var current = node;
    var pointer_count: u32 = 0;

    for (0..spelling_depth_max) |_| {
        switch (current.kind()) {
            .ident => {
                const named = named_by(context, current) orelse return null;

                switch (named) {
                    .alias => |target| current = target,
                    .head => |head| return .{ .head = head, .pointer_count = pointer_count },
                }
            },
            .index_expr, .index_list_expr, .paren_expr => {
                current = current.child_first() orelse return null;
            },
            .selector_expr => {
                const imported = imported_by(context, current) orelse return null;

                return .{ .head = .{ .imported = imported }, .pointer_count = pointer_count };
            },
            .star_expr => {
                current = current.child_first() orelse return null;
                pointer_count += 1;
            },
            else => {
                const head = shape_of(current) orelse return null;

                return .{ .head = head, .pointer_count = pointer_count };
            },
        }
    }

    return null;
}

pub fn standard_of(standard: *const Standard) ?Type {
    assert(standard.name.len > 0);

    if (standard_type(standard, "")) |held| return held;
    if (standard_type(standard, "()") == null) return null;
    return .of(&.{ .standard = standard.* });
}

pub fn standard_type_named(imported: *const Imported) ?Type {
    assert(imported.name.len > 0);

    for (std.enums.values(go_standard.Named)) |named| {
        const held = spelled_standard(named);

        if (!std.mem.eql(u8, held.name, imported.name)) continue;
        if (std.mem.eql(u8, held.path, imported.path)) return .of(&.{ .imported = held });
    }

    return null;
}

pub fn underlying(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    var current = held.*;

    for (0..alias_depth_max) |_| {
        if (current.pointer_count > 0) return current;

        const declared = switch (current.head) {
            .declared => |view| view,
            else => return current,
        };

        const specification = declared.as_specification() orelse return null;

        current = spelled(context, specification.type_spelled() orelse return null) orelse
            return null;
    }

    return null;
}

pub fn value_of(context: *const Context, held: *const Type) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= spelling_depth_max);

    const inner = pointed_at(context, held) orelse return null;

    return switch (inner.head) {
        .elements => |element| spelled(context, element),
        .predeclared => |name| if (std.mem.eql(u8, name, "string"))
            .of(&.{ .predeclared = "rune" })
        else
            null,
        .shape => |shape| switch (shape.kind()) {
            .array_type, .map_type => spelled(context, shape.children().last() orelse return null),
            .func_type => yielded(context, shape, 1),
            else => null,
        },
        .declared, .imported, .parameter, .standard, .unresolved => null,
    };
}

fn declares(context: *const Context, field: GoView, name: []const u8) bool {
    assert(name.len > 0);
    assert(field.kind() == .field);

    const held = field.as_field().?;
    var names = held.names();

    if (names.remaining == 0) {
        const embedded = embedded_name(held.type_of() orelse return false) orelse return false;

        return std.mem.eql(u8, embedded.text(context.source), name);
    }

    for (0..names.remaining) |_| {
        const declared = names.next() orelse break;
        if (std.mem.eql(u8, declared.text(context.source), name)) return true;
    }

    return false;
}

fn field_at(node: GoView) ?GoView {
    var current = node;

    for (0..name_node_depth_max + 1) |_| {
        if (current.kind() == .field) return current;

        current = current.parent() orelse return null;
    }

    return null;
}

fn method_of(context: *const Context, held: *const Type, name: []const u8) ?GoView {
    assert(name.len > 0);
    assert(held.pointer_count <= spelling_depth_max);

    if (held.pointer_count > 1) return null;

    const specification = switch (held.head) {
        .declared => |view| view,
        else => return null,
    };

    const declared = specification.child_first() orelse return null;
    if (!is_package_level(specification)) return null;

    const holder = declared.text(context.source);
    const method = context.tables.method_of(&.{ .held = holder, .name = name }) orelse return null;
    const container = method.container orelse return null;
    if (!std.mem.eql(u8, container.text(context.source), holder)) return null;

    const function = context.view(method.node).go.as_function() orelse return null;

    return function.signature();
}

fn named_by(context: *const Context, name: GoView) ?Named {
    assert(name.kind() == .ident);

    const text = name.text(context.source);
    const resolution = resolution_of(context, name) orelse return null;

    switch (resolution) {
        .bound => |index| {
            const binding = context.front.bindings().at(index);
            if (binding.class != .type) return null;

            const holder = context.view(binding.node).go.parent() orelse return null;
            if (holder.kind() != .type_spec) return .{ .head = .parameter };
            if (holder.token_first(.equal) == null) return .{ .head = .{ .declared = holder } };

            const specification = holder.as_specification().?;

            return .{ .alias = specification.type_spelled() orelse return null };
        },
        .builtin => return .{ .head = .{ .predeclared = text } },
        .external, .maybe, .unresolved => return .{ .head = .{ .unresolved = text } },
    }
}

fn shape_of(node: GoView) ?Head {
    assert(node.index() > 0);

    return switch (node.kind()) {
        .array_type,
        .chan_type,
        .func_type,
        .interface_type,
        .map_type,
        .struct_type,
        => .{ .shape = node },
        .ellipsis => .{ .elements = node.child_first() orelse return null },
        else => null,
    };
}

fn spelled_standard(named: go_standard.Named) Imported {
    const imported: Imported = switch (named) {
        .context => .{ .name = "Context", .path = "context" },
        .duration => .{ .name = "Duration", .path = "time" },
        .point => .{ .name = "Point", .path = "image" },
        .rectangle => .{ .name = "Rectangle", .path = "image" },
        .time => .{ .name = "Time", .path = "time" },
        .wait_status => .{ .name = "WaitStatus", .path = "syscall" },
    };

    assert(imported.name.len > 0);

    return imported;
}

fn standard_member_of(held: *const Type, name: []const u8) ?Type {
    assert(name.len > 0);
    assert(held.pointer_count <= spelling_depth_max);

    if (held.pointer_count > 1) return null;

    return switch (held.head) {
        .imported => |imported| standard_of(&.{
            .holder = imported.name,
            .name = name,
            .path = imported.path,
        }),
        else => null,
    };
}

fn standard_type(standard: *const Standard, suffix: []const u8) ?Type {
    assert(standard.name.len > 0);
    assert(suffix.len <= 2);

    const mark = if (standard.holder.len == 0) "" else ".";
    var buffer: [standard_key_bytes_max]u8 = undefined;

    const key = std.mem.print(&buffer, "{s}.{s}{s}{s}{s}", .{
        standard.path,
        standard.holder,
        mark,
        standard.name,
        suffix,
    }) catch |err| switch (err) {
        error.NoSpaceLeft => return null,
    };

    for (&go_standard.members) |*member| {
        if (std.mem.eql(u8, member.key, key)) {
            return .of(&.{ .imported = spelled_standard(member.named) });
        }
    }

    return null;
}

fn yielded(context: *const Context, iterator: GoView, index: u32) ?Type {
    assert(iterator.kind() == .func_type);
    assert(context.front.language == .go);

    const parameters = lists_of(iterator).parameters orelse return null;
    const yield = spelled(context, field_type_at(parameters, 0) orelse return null) orelse
        return null;
    const plain = underlying(context, &yield) orelse return null;
    const shape = shaped(&plain) orelse return null;
    if (shape.kind() != .func_type) return null;

    const passed = lists_of(shape).parameters orelse return null;

    return spelled(context, field_type_at(passed, index) orelse return null);
}
