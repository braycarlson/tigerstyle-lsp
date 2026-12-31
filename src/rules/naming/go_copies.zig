const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_types = @import("../go_types.zig");
const go_values = @import("../go_values.zig");
const naming_support = @import("support.zig");
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const Reach = naming_support.Reach;
const Place = struct { is_addressed: bool, reach: Reach, view: GoView };
const place_depth_max: u32 = 64;

pub fn changes_through(context: *const Context, reference: GoView) Reach {
    assert(context.front.language == .go);
    assert(reference.span().end() <= context.source.len);

    const place = place_of(context, reference) orelse return .nothing;
    if (place.is_addressed) return place.reach;

    const parent = place.view.parent() orelse return .nothing;
    const is_a_part = place.reach == .part;

    const is_changed = switch (parent.kind()) {
        .assign_stmt => is_a_part and is_assigned(context, place.view),
        .inc_dec_stmt => is_a_part,
        .range_stmt => is_a_part and is_a_loop_target(place.view),
        .slice_expr => return if (is_lent(context, place.view)) .part else .nothing,
        .unary_expr => parent.token_first(.ampersand) != null,
        else => false,
    };

    return if (is_changed) place.reach else .nothing;
}

pub fn is_a_value(context: *const Context, expression: GoView) bool {
    assert(expression.span().end() <= context.source.len);

    const held = go_values.type_of(context, expression) orelse return false;
    const plain = go_types.underlying(context, &held) orelse return false;
    const shape = go_types.shaped(&plain) orelse return false;

    return switch (shape.kind()) {
        .array_type => go_types.array_length(shape) != null,
        .struct_type => true,
        else => false,
    };
}

fn is_a_loop_target(place: GoView) bool {
    const loop = place.parent().?;

    assert(loop.kind() == .range_stmt);

    const assign = loop.token_first(.equal) orelse return false;

    return place.token_end() <= assign;
}

fn is_assigned(context: *const Context, place: GoView) bool {
    const statement = place.parent().?;

    assert(statement.kind() == .assign_stmt);

    var positions = statement.positions();
    const end = place.token_end();

    for (0..context.tokens.len) |_| {
        const position = positions.next() orelse return false;
        if (position < end) continue;

        switch (statement.token_kind(position)) {
            .comma, .comment => continue,
            else => return naming_support.assigns(context.front_text(position)),
        }
    }

    return false;
}

fn is_lent(context: *const Context, place: GoView) bool {
    assert(place.span().end() <= context.source.len);

    const slice = place.parent().?;

    assert(slice.kind() == .slice_expr);

    const operand = slice.child_first() orelse return false;
    if (operand.index() != place.index()) return false;

    const held = go_values.type_of(context, place) orelse return true;

    return !leaves_the_value(context, &held);
}

fn is_on_a_pointer(context: *const Context, signature: GoView) bool {
    assert(signature.kind() == .func_type);

    const receiver = go_types.lists_of(signature).receiver orelse return false;
    const spelled = go_types.field_type_at(receiver, 0) orelse return false;
    const held = go_types.spelled(context, spelled) orelse return false;

    return held.pointer_count > 0;
}

fn leaves_the_value(context: *const Context, held: *const go_types.Type) bool {
    assert(context.front.language == .go);

    const plain = go_types.underlying(context, held) orelse return false;
    if (plain.pointer_count > 0) return true;

    return switch (plain.head) {
        .declared, .imported, .parameter, .unresolved => false,
        .elements, .predeclared, .standard => true,
        .shape => |shape| switch (shape.kind()) {
            .array_type => go_types.array_length(shape) == null,
            .struct_type => false,
            else => true,
        },
    };
}

fn place_in(context: *const Context, place: *const Place, parent: GoView) ?Place {
    assert(!place.is_addressed);
    assert(parent.kind() == .index_expr or parent.kind() == .selector_expr);

    const first = parent.child_first() orelse return null;
    if (first.index() != place.view.index()) return null;

    const part: Place = .{ .is_addressed = false, .reach = .part, .view = parent };
    const held = go_values.type_of(context, place.view) orelse return part;

    if (selected_by(context, &held, parent)) |member| {
        if (member.is_behind_a_pointer) return null;

        switch (member.found) {
            .field, .standard => {},
            .method => |signature| {
                if (!is_on_a_pointer(context, signature)) return null;
                return .{ .is_addressed = true, .reach = place.reach, .view = place.view };
            },
        }
    }

    return if (leaves_the_value(context, &held)) null else part;
}

fn place_of(context: *const Context, reference: GoView) ?Place {
    assert(reference.index() < reference.tree.count());

    var place: Place = .{ .is_addressed = false, .reach = .whole, .view = reference };

    for (0..place_depth_max) |_| {
        const parent = place.view.parent() orelse return null;

        switch (parent.kind()) {
            .index_expr, .selector_expr => {
                place = place_in(context, &place, parent) orelse return null;
            },
            .paren_expr => place.view = parent,
            else => return place,
        }

        if (place.is_addressed) return place;
    }

    return null;
}

fn selected_by(
    context: *const Context,
    held: *const go_types.Type,
    place: GoView,
) ?go_types.Member {
    assert(place.kind() == .index_expr or place.kind() == .selector_expr);

    if (place.kind() == .index_expr) return null;

    const name = place.children().last() orelse return null;
    if (name.kind() != .ident) return null;
    return go_types.member_selected(context, held, name.text(context.source));
}
