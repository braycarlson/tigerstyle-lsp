const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming_support = @import("support.zig");
const OdinResolver = @import("../odin_resolver.zig");
const OdinView = scylla.odin.View;
const Reach = naming_support.Reach;
const Place = struct { reach: Reach, view: OdinView };
const place_depth_max: u32 = 64;

pub fn changes_through(types: *const OdinResolver, reference: OdinView) Reach {
    assert(types.context.front.language == .odin);
    assert(reference.span().end() <= types.context.source.len);

    const place = place_of(types, reference) orelse return .nothing;
    const parent = place.view.parent() orelse return .nothing;
    const is_a_part = place.reach == .part;

    const is_changed = switch (parent.kind()) {
        .assignment_statement, .update_statement => is_a_part and is_assigned(types, place.view),
        .for_statement, .in_expression, .slice_expression => {
            return if (is_lent(types, place.view)) .part else .nothing;
        },
        .selector_call_expression => passes_its_address(types, place.view),
        .unary_expression => is_address(parent),
        else => false,
    };

    return if (is_changed) place.reach else .nothing;
}

pub fn is_a_value(types: *const OdinResolver, expression: OdinView) bool {
    assert(types.context.front.language == .odin);
    assert(expression.span().end() <= types.context.source.len);

    const base = base_at(types, expression) orelse return false;

    return switch (base.head()) {
        .array, .dynamic_array, .layout, .map => true,
        .basic => |basic| basic.family == .any or basic.family == .complex,
        .declared, .form => switch ((types.declaration_of(&base) orelse return false).kind()) {
            .bit_field_declaration,
            .bit_field_type,
            .matrix,
            .matrix_type,
            .struct_declaration,
            .struct_type,
            .union_declaration,
            .union_type,
            => true,
            else => false,
        },
        .multi_pointer,
        .pointer,
        .procedure,
        .slice,
        .specialized,
        .spelled,
        .unknown,
        => false,
    };
}

fn base_at(types: *const OdinResolver, place: OdinView) ?OdinResolver.Type {
    assert(place.index() < place.tree.count());

    const held = switch (types.operand_of(place)) {
        .typed => |typed| typed,
        .unknown, .untyped => return null,
    };

    assert(held.count > 0);

    return types.base_of(&held);
}

fn is_address(expression: OdinView) bool {
    assert(expression.index() < expression.tree.count());

    if (expression.kind() != .unary_expression) return false;

    return expression.holds(.ampersand);
}

fn is_assigned(types: *const OdinResolver, place: OdinView) bool {
    const statement = place.parent().?;

    assert(statement.child_first() != null);

    var positions = statement.positions();
    const end = place.token_end();

    for (0..types.context.tokens.len) |_| {
        const position = positions.next() orelse return false;
        if (position < end) continue;

        switch (statement.token_kind(position)) {
            .comma, .comment => continue,
            else => return naming_support.assigns(types.context.front_text(position)),
        }
    }

    return false;
}

fn is_behind_a_pointer(types: *const OdinResolver, access: OdinView) bool {
    assert(access.kind() == .index_expression or access.kind() == .member_expression);

    if (access.kind() == .index_expression) return false;

    const place = access.child_first() orelse return false;
    const name = access.children().last() orelse return false;
    if (name.kind() != .identifier_node) return false;
    if (name.index() == place.index()) return false;

    const base = base_at(types, place) orelse return false;
    const field = types.field_selected(&base, name.span()) orelse return false;

    return field.is_behind_a_pointer;
}

fn is_lent(types: *const OdinResolver, place: OdinView) bool {
    assert(place.index() < place.tree.count());

    const parent = place.parent().?;

    assert(place.token_end() <= parent.token_end());

    const first = parent.child_first() orelse return false;

    const is_taken = switch (parent.kind()) {
        .for_statement => is_walked_by_address(place),
        .in_expression => return is_address(first) and !is_shared(types, place, .member_expression),
        .slice_expression => first.index() == place.index(),
        else => unreachable,
    };

    return is_taken and !is_shared(types, place, .index_expression);
}

fn is_shared(types: *const OdinResolver, place: OdinView, access: scylla.odin.Kind) bool {
    assert(access == .index_expression or access == .member_expression);
    assert(place.index() < place.tree.count());

    const base = base_at(types, place) orelse return false;
    if (access == .member_expression) return base.head() == .pointer;

    return switch (base.head()) {
        .dynamic_array, .map, .multi_pointer, .pointer, .slice => true,
        .layout => |layout| layout == .soa_dynamic or layout == .soa_slice,
        else => false,
    };
}

fn is_walked_by_address(place: OdinView) bool {
    const loop = place.parent().?;

    assert(loop.kind() == .for_statement);

    var names = loop.children_of(.unary_expression);

    for (0..names.remaining) |_| {
        const name = names.next() orelse return false;
        if (is_address(name)) return true;
    }

    return false;
}

fn passes_its_address(types: *const OdinResolver, place: OdinView) bool {
    assert(place.index() < place.tree.count());

    const call = place.parent().?;

    assert(call.kind() == .selector_call_expression);

    const invoked = call.children().last() orelse return false;
    if (invoked.kind() != .call_expression) return false;
    if (invoked.index() == place.index()) return false;

    const name = invoked.child_first() orelse return false;
    if (name.kind() != .identifier_node) return false;

    const base = base_at(types, place) orelse return false;
    if (base.head() == .pointer) return false;

    const field = types.field_selected(&base, name.span()) orelse return false;
    if (field.is_behind_a_pointer) return false;

    const procedure = types.procedure_spelled(field.typed) orelse return false;
    const parameters = procedure.child_first_of(.parameters) orelse return false;
    const receiver = parameters.child_first() orelse return false;
    const spelled = receiver.child_first_of(.type) orelse return false;

    return types.base_of(&types.type_spelled(spelled)).head() == .pointer;
}

fn place_of(types: *const OdinResolver, reference: OdinView) ?Place {
    assert(reference.index() < reference.tree.count());

    var place: Place = .{ .reach = .whole, .view = reference };

    for (0..place_depth_max) |_| {
        const parent = place.view.parent() orelse return null;

        switch (parent.kind()) {
            .index_expression, .member_expression => {
                const first = parent.child_first() orelse return null;
                if (first.index() != place.view.index()) return null;
                if (is_shared(types, place.view, parent.kind())) return null;
                if (is_behind_a_pointer(types, parent)) return null;

                place = .{ .reach = .part, .view = parent };
            },
            .parenthesized_expression => place.view = parent,
            else => return place,
        }
    }

    return null;
}
