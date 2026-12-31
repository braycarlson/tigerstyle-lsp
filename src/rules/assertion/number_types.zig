const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_types = @import("../go_types.zig");
const odin_packages = @import("../odin_packages.zig");
const odin_types = @import("../odin_types.zig");
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const OdinResolver = @import("../odin_resolver.zig");
const OdinView = scylla.odin.View;
const Token = scylla.Token;
const View = scylla.View;
const word_in = scylla.scan.word_in;

const go_names = [_][]const u8{
    "byte",
    "complex128",
    "complex64",
    "float32",
    "float64",
    "int",
    "int16",
    "int32",
    "int64",
    "int8",
    "rune",
    "uint",
    "uint16",
    "uint32",
    "uint64",
    "uint8",
    "uintptr",
};

const odin_builtin_package = "base:builtin";
const odin_step_count_max: u32 = 64;
const optional_name = "Maybe";

pub fn converts(context: *const Context, callee: Token) bool {
    assert(callee.end() <= context.source.len);

    switch (context.front.language) {
        .go, .odin => {},
        .css, .javascript, .markup, .python, .rust, .typescript, .zig => return false,
    }

    if (callee.kind != .identifier) return false;

    return is_a_number(context, context.view_at(.name, callee.offset) orelse return false);
}

pub fn is_a_number(context: *const Context, spelled: View) bool {
    assert(spelled.index() < context.front.node_count());

    return switch (spelled) {
        .go => |held| is_a_go_number(context, held),
        .odin => |held| is_an_odin_number(context, held),
        .javascript, .python, .rust, .zig => false,
    };
}

fn is_a_go_number(context: *const Context, node: GoView) bool {
    assert(context.front.language == .go);
    assert(node.index() < node.tree.count());

    const spelled = go_types.spelled(context, node) orelse return false;
    const held = go_types.underlying(context, &spelled) orelse return false;
    if (held.pointer_count > 0) return false;

    return switch (held.head) {
        .predeclared => |name| word_in(&go_names, name),
        .declared,
        .elements,
        .imported,
        .parameter,
        .shape,
        .standard,
        .unresolved,
        => false,
    };
}

fn is_a_builtin_member(context: *const Context, name: OdinView) bool {
    assert(name.kind() == .identifier_node);
    assert(context.reference_at(name.span().offset) == null);

    const above = name.parent() orelse return false;
    const is_called = above.kind() == .call_expression;
    const access = if (is_called) above.parent() orelse return false else above;

    switch (access.kind()) {
        .field_type, .member_expression => {},
        else => return false,
    }

    const module = access.child_first() orelse return false;
    if (module.kind() != .identifier_node) return false;

    const package = odin_packages.path_of(context, module.span()) orelse return false;

    return std.mem.eql(u8, package, odin_builtin_package);
}

fn is_an_odin_number(context: *const Context, node: OdinView) bool {
    assert(context.front.language == .odin);
    assert(node.index() < node.tree.count());

    var current = node;

    for (0..odin_step_count_max) |_| {
        if (current.kind() == .identifier_node) {
            const binding = odin_types.binding_of(context, current);
            if (binding == null) return names_a_basic_number(context, current);
        }

        const inner = switch (current.kind()) {
            .call_expression, .polymorphic_type => optional_inner(context, current),
            .distinct_type, .parenthesized_expression, .type => current.child_first(),
            .field_type, .member_expression => current.children().last(),
            .identifier_node => odin_types.aliased_by(context, current),
            else => null,
        };

        current = inner orelse return false;
    }

    return false;
}

fn names_a_basic_number(context: *const Context, name: OdinView) bool {
    assert(name.kind() == .identifier_node);

    if (context.reference_at(name.span().offset) == null) {
        if (!is_a_builtin_member(context, name)) return false;
    }

    const basic = OdinResolver.basic_named(context.span_text(name.span())) orelse return false;

    return switch (basic.family) {
        .complex, .float, .integer, .rune => true,
        .any, .boolean, .raw_pointer, .string, .typeid => false,
    };
}

fn optional_inner(context: *const Context, node: OdinView) ?OdinView {
    assert(node.kind() == .call_expression or node.kind() == .polymorphic_type);

    var children = node.children();
    const first = children.next() orelse return null;
    const name = if (first.kind() == .type) first.child_first() orelse return null else first;
    if (name.kind() != .identifier_node) return null;
    if (!std.mem.eql(u8, context.span_text(name.span()), optional_name)) return null;
    if (odin_types.binding_of(context, name) != null) return null;
    return children.next();
}
