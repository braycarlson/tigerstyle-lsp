const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("context.zig");
const OdinView = scylla.odin.View;
const word_in = scylla.scan.word_in;

const Step = union(enum) {
    element,
    member: OdinView,
    slice,
};

const binders = [_][]const u8{ ":", "::", ":=" };
const embedded_count_max: u32 = 8;
const place_depth_max: u32 = 32;
const using_word = "using";
const wrapper_depth_max: u32 = 16;

pub fn aliased_by(context: *const Context, name: OdinView) ?OdinView {
    assert(context.front.language == .odin);
    assert(name.kind() == .identifier_node);

    const binding = binding_of(context, name) orelse return null;
    const above = declaration_of(context, binding) orelse return null;
    if (above.kind() != .const_declaration) return null;
    return initializer_of(context, binding);
}

pub fn binding_of(context: *const Context, name: OdinView) ?u32 {
    assert(context.front.language == .odin);
    assert(name.kind() == .identifier_node);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(name.span()) orelse return null;

    return bindings.reference_at(found).resolution.bound;
}

pub fn declared_type(context: *const Context, binding: u32) ?OdinView {
    assert(context.front.language == .odin);
    assert(binding < context.front.bindings().count());

    const above = declaration_of(context, binding) orelse return null;

    return above.child_first_of(.type);
}

pub fn initializer_of(context: *const Context, binding: u32) ?OdinView {
    const bindings = context.front.bindings();

    assert(context.front.language == .odin);
    assert(binding < bindings.count());

    const above = declaration_of(context, binding) orelse return null;

    switch (above.kind()) {
        .assignment_statement, .const_declaration, .default_parameter => {},
        else => return null,
    }

    const written_at = binder_offset(context, above) orelse return null;
    var children = above.children();
    var name_count: u32 = 0;
    var ordinal: ?u32 = null;
    var value_count: u32 = 0;
    var value: ?OdinView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.span().offset < written_at) {
            if (child.node == bindings.at(binding).node) ordinal = name_count;

            name_count += 1;

            continue;
        }

        if (value_count == ordinal) value = child;

        value_count += 1;
    }

    if (value_count != name_count) return null;
    return value;
}

pub fn place_type(context: *const Context, place: OdinView) ?OdinView {
    assert(context.front.language == .odin);
    assert(place.node < context.front.node_count());

    var steps: [place_depth_max]Step = undefined;
    var step_count: u32 = 0;
    var current = place;

    for (0..place_depth_max) |_| {
        const step: ?Step = switch (current.kind()) {
            .address, .parenthesized_expression => null,
            .index_expression => .element,
            .member_expression => .{ .member = current.children().last() orelse return null },
            .slice_expression => .slice,
            else => break,
        };

        if (step) |held| {
            steps[step_count] = held;
            step_count += 1;
        }

        current = current.child_first() orelse return null;
    }

    var held = base_type(context, current) orelse return null;

    for (0..step_count) |taken| {
        held = switch (steps[step_count - taken - 1]) {
            .element => element_type(context, held),
            .member => |member| member_type(context, held, context.span_text(member.span())),
            .slice => held,
        } orelse return null;
    }

    return held;
}

pub fn primitive_name(context: *const Context, spelled: OdinView) ?[]const u8 {
    assert(context.front.language == .odin);
    assert(spelled.node < context.front.node_count());

    const held = resolved(context, spelled);
    if (held.kind() != .identifier_node) return null;
    if (binding_of(context, held) != null) return null;
    return context.span_text(held.span());
}

pub fn returned_type(context: *const Context, call: OdinView) ?OdinView {
    assert(call.kind() == .call_expression);
    assert(call.node < context.front.node_count());

    const callee = call.child_first() orelse return null;
    if (callee.kind() != .identifier_node) return null;

    const above = declaration_of(context, binding_of(context, callee) orelse return null) orelse
        return null;
    const procedure = above.child_first_of(.procedure) orelse return null;
    const spelled = procedure.child_first_of(.type) orelse return null;
    const results = spelled.child_first_of(.tuple_type) orelse return spelled;
    if (results.children().count() != 1) return null;

    const result = results.child_first() orelse return null;

    return result.child_first_of(.type);
}

fn base_type(context: *const Context, base: OdinView) ?OdinView {
    assert(context.front.language == .odin);
    assert(base.node < context.front.node_count());

    if (base.kind() == .@"struct") return base.child_first();
    if (base.kind() != .identifier_node) return null;

    const binding = binding_of(context, base) orelse return null;
    if (declared_type(context, binding)) |spelled| return spelled;

    const value = initializer_of(context, binding) orelse return null;
    const literal = if (value.kind() == .unary_expression)
        value.child_first() orelse return null
    else
        value;

    if (literal.kind() != .@"struct") return null;
    return literal.child_first();
}

fn binder_offset(context: *const Context, declaration: OdinView) ?u32 {
    assert(context.front.language == .odin);
    assert(declaration.node < context.front.node_count());

    var positions = declaration.positions();

    for (0..context.front.tokens().len) |_| {
        const position = positions.next() orelse return null;
        if (!word_in(&binders, context.front_text(position))) continue;
        return context.front_token(position).offset;
    }

    return null;
}

fn declaration_of(context: *const Context, binding: u32) ?OdinView {
    const bindings = context.front.bindings();

    assert(context.front.language == .odin);
    assert(binding < bindings.count());

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return null;
    return context.view(node).odin.parent();
}

fn element_type(context: *const Context, spelled: OdinView) ?OdinView {
    assert(context.front.language == .odin);
    assert(spelled.node < context.front.node_count());

    const held = resolved(context, spelled);

    switch (held.kind()) {
        .array_type, .map_type => {},
        else => return null,
    }

    const element = held.children().last() orelse return null;
    if (element.kind() != .type) return null;
    return element;
}

fn embeds_its_type(context: *const Context, field: OdinView) bool {
    assert(context.front.language == .odin);
    assert(field.node < context.front.node_count());

    return std.mem.eql(u8, context.front_text(field.token_start()), using_word);
}

fn field_type(context: *const Context, item: OdinView, name: []const u8) ?OdinView {
    assert(item.node < context.front.node_count());
    assert(name.len > 0);

    var children = item.children();
    var named = false;

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .field, .struct_member => {
                if (names_the_field(context, child, name)) return child.child_first_of(.type);
            },
            .identifier_node => named = std.mem.eql(u8, context.span_text(child.span()), name),
            .type => if (named) return child,
            else => {},
        }
    }

    return null;
}

fn item_of(context: *const Context, spelled: OdinView) ?OdinView {
    assert(context.front.language == .odin);
    assert(spelled.node < context.front.node_count());

    const held = resolved(context, spelled);

    switch (held.kind()) {
        .bit_field_type, .struct_type => return held,
        .identifier_node => {},
        else => return null,
    }

    const item = declaration_of(context, binding_of(context, held) orelse return null) orelse
        return null;

    if (item.kind() == .struct_declaration) return item;
    if (item.kind() == .bit_field_declaration) return item;
    return null;
}

fn member_type(context: *const Context, spelled: OdinView, name: []const u8) ?OdinView {
    assert(context.front.language == .odin);
    assert(spelled.node < context.front.node_count());
    assert(name.len > 0);

    var items: [embedded_count_max]OdinView = undefined;
    var item_count: u32 = 1;

    items[0] = item_of(context, spelled) orelse return null;

    for (0..embedded_count_max) |index| {
        if (index == item_count) return null;
        if (field_type(context, items[index], name)) |found| return found;

        var fields = items[index].children();

        for (0..fields.remaining) |_| {
            const field = fields.next() orelse break;
            if (item_count == embedded_count_max) break;
            if (!embeds_its_type(context, field)) continue;

            const embedded = field.child_first_of(.type) orelse continue;

            items[item_count] = item_of(context, embedded) orelse continue;
            item_count += 1;
        }
    }

    return null;
}

fn names_the_field(context: *const Context, field: OdinView, name: []const u8) bool {
    assert(field.node < context.front.node_count());
    assert(name.len > 0);

    var names = field.children_of(.identifier_node);

    for (0..context.front.node_count()) |_| {
        const named = names.next() orelse return false;
        if (std.mem.eql(u8, context.span_text(named.span()), name)) return true;
    }

    return false;
}

fn resolved(context: *const Context, spelled: OdinView) OdinView {
    assert(context.front.language == .odin);
    assert(spelled.node < context.front.node_count());

    var current = spelled;

    for (0..wrapper_depth_max) |_| {
        const inner = switch (current.kind()) {
            .distinct_type, .pointer_type, .polymorphic_type, .type => current.child_first(),
            .identifier_node => aliased_by(context, current),
            else => null,
        };

        current = inner orelse return current;
    }

    return current;
}
