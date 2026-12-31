const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const HandOvers = @import("hand_overs.zig");
const Context = @import("context.zig");
const Span = scylla.Span;
const View = scylla.View;

pub const Target = struct {
    container: ?Span,
    owner: u32,
};

const chain_depth_max: u32 = 16;

pub fn name_of(context: *const Context, access: View) ?Span {
    assert(access == .javascript);
    assert(access.span().end() <= context.source.len);

    const member = access.javascript.as_member() orelse return null;
    const property = member.property() orelse return null;

    if (access.javascript.kind() == .subscript_expression) {
        if (property.kind() != .string_node) return null;
        return unquoted(context, .{ .javascript = property });
    }

    return property.span();
}

pub fn is_plain(context: *const Context, access: View) bool {
    assert(access == .javascript);
    assert(access.span().end() <= context.source.len);

    if (access.javascript.kind() != .member_expression) return false;
    if (access.javascript.child_first_of(.optional_chain) != null) return false;

    const object = access.child_first() orelse return false;

    return switch (object.javascript.kind()) {
        .identifier_node, .this => true,
        else => false,
    };
}

pub fn reaches(context: *const Context, access: View, target: Target) bool {
    assert(access == .javascript);
    assert(access.index() < context.front.node_count());
    if (target.container) |container| assert(container.end() <= context.source.len);

    const member = access.javascript.as_member() orelse return false;
    const object = HandOvers.js_unwrap_value_down(.{ .javascript = member.object() orelse {
        return false;
    } });

    if (target.container) |container| {
        const spelled = if (object.javascript.kind() == .identifier_node)
            object.span()
        else
            name_of(context, object);

        if (spelled) |name| {
            if (std.mem.eql(u8, context.span_text(name), context.span_text(container))) {
                return true;
            }
        }
    }

    const held = container_of(context, object) orelse return false;

    return held.index() == target.owner;
}

fn container_of(context: *const Context, expression: View) ?View {
    assert(expression == .javascript);
    assert(expression.index() < context.front.node_count());

    var names: [chain_depth_max]Span = undefined;
    var count: u32 = 0;
    var current = HandOvers.js_unwrap_value_down(expression);

    for (0..chain_depth_max) |_| {
        const member = current.javascript.as_member() orelse break;

        names[count] = name_of(context, current) orelse return null;
        count += 1;

        current = HandOvers.js_unwrap_value_down(.{
            .javascript = member.object() orelse return null,
        });
    }

    var held = base_of(context, current) orelse return null;

    for (0..count) |step| {
        held = member_container(context, held, names[count - 1 - step]) orelse return null;
    }

    assert(is_a_container(held));

    return held;
}

fn base_of(context: *const Context, base: View) ?View {
    assert(base == .javascript);
    assert(base.index() < context.front.node_count());

    if (is_a_container(base)) return base;

    if (base.javascript.kind() == .this) {
        const held = HandOvers.js_container_at(context, base.span().offset);
        if (held >= context.front.node_count()) return null;
        return context.view(held);
    }

    if (base.javascript.kind() != .identifier_node) return null;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(base.span()) orelse return null;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| bindings.at(index),
        else => return null,
    };

    if (bound.node >= context.front.node_count()) return null;

    const declaring = context.view(bound.node).declaring_of();
    if (is_a_container(declaring)) return declaring;
    if (declaring.javascript.kind() != .variable_declarator) return null;

    const declaration = declaring.as_declaration() orelse return null;

    return container_value(declaration.value() orelse return null);
}

fn member_container(context: *const Context, container: View, name: Span) ?View {
    assert(is_a_container(container));
    assert(name.end() <= context.source.len);

    const members = if (container.javascript.kind() == .object)
        container
    else
        class_body_of(container) orelse return null;

    const wanted = context.span_text(name);
    var children = members.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.javascript.kind()) {
            .field_definition, .pair, .public_field_definition => {},
            else => continue,
        }

        const key = member_key(context, child) orelse continue;
        if (!std.mem.eql(u8, context.span_text(key), wanted)) continue;

        const value = child.children().last() orelse return null;

        return container_value(value);
    }

    return null;
}

fn class_body_of(class: View) ?View {
    assert(class == .javascript);
    assert(class.index() < class.node_count());

    const body = class.javascript.child_first_of(.class_body) orelse return null;

    return .{ .javascript = body };
}

fn member_key(context: *const Context, member: View) ?Span {
    assert(member == .javascript);
    assert(member.span().end() <= context.source.len);

    var children = member.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.javascript.kind()) {
            .private_property_identifier, .property_identifier => return child.span(),
            .string_node => return unquoted(context, child),
            else => {},
        }
    }

    return null;
}

fn container_value(value: View) ?View {
    assert(value == .javascript);
    assert(value.index() < value.node_count());

    const held = HandOvers.js_unwrap_value_down(value);

    return if (is_a_container(held)) held else null;
}

fn is_a_container(view: View) bool {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    return switch (view.javascript.kind()) {
        .abstract_class_declaration, .class, .class_declaration, .object => true,
        else => false,
    };
}

fn unquoted(context: *const Context, literal: View) ?Span {
    assert(literal == .javascript);
    assert(literal.javascript.kind() == .string_node);

    const span = literal.span();
    if (span.length <= 2) return null;

    assert(span.end() <= context.source.len);

    return .{ .length = span.length - 2, .offset = span.offset + 1 };
}
