const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const OdinResolver = @import("../odin_resolver.zig");
const OdinView = scylla.odin.View;
pub const Called = struct { callee: u32, loop: u32, separator: u32 };
const alias_count_max: u32 = 8;
const member_count_max: u32 = 64;
const reverse_tag = "#reverse";

pub fn iterates(context: *const Context, called: *const Called) ?bool {
    assert(context.front.language == .odin);
    assert(called.loop < called.separator);
    assert(called.separator < called.callee);

    if (walks_a_sequence(context, called)) return false;

    const types: OdinResolver = .init(context);
    const name = types.name_at(called.callee) orelse return null;
    const procedure = procedure_called(&types, name) orelse return null;
    const is_group = procedure.kind() == .overloaded_procedure_declaration;
    if (is_group) return group_ends_a_loop(&types, procedure);
    return ends_a_loop(context, procedure);
}

pub fn returns_end_with_bool(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var inner = scan.trim_ascii(text);
    const grouped = inner.len >= 2 and inner[0] == '(' and inner[inner.len - 1] == ')';

    if (grouped) {
        inner = scan.trim_ascii(inner[1 .. inner.len - 1]);
    }

    if (inner.len > 0) {
        if (inner[inner.len - 1] == ',') {
            inner = scan.trim_ascii(inner[0 .. inner.len - 1]);
        }
    }

    if (inner.len == 0) return false;

    var depth: u32 = 0;
    var start_last: usize = 0;

    for (inner, 0..) |byte, offset| {
        const byte_opens = byte == '(' or byte == '[' or byte == '{';
        if (byte_opens) depth += 1;

        const byte_closes = byte == ')' or byte == ']' or byte == '}';
        if (byte_closes) depth -|= 1;

        if (depth == 0) {
            if (byte == ',') start_last = offset + 1;
        }
    }

    var item = scan.trim_ascii(inner[start_last..]);

    if (std.mem.findScalar(u8, item, ':')) |colon| {
        item = scan.trim_ascii(item[colon + 1 ..]);
    }

    return std.mem.eql(u8, item, "bool");
}

fn declared_by(types: *const OdinResolver, name: OdinView) ?OdinView {
    assert(name.kind() == .identifier_node);

    var current = name;

    for (0..alias_count_max) |_| {
        const binding = switch (types.bound_at(current)) {
            .none, .several => return null,
            .one => |bound| bound,
        };

        const holder = types.holder_of(binding) orelse return null;

        switch (holder.kind()) {
            .overloaded_procedure_declaration, .procedure_declaration => return holder,
            else => {},
        }

        if (holder.child_first_of(.type)) |typed| return types.procedure_spelled(typed);

        const value = types.value_of(holder, binding) orelse return null;
        if (value.ordinal != null) return null;
        if (value.view.kind() == .procedure) return value.view;
        if (value.view.kind() == .member_expression) return procedure_held(types, value.view);
        if (value.view.kind() != .identifier_node) return null;

        current = value.view;
    }

    return null;
}

fn ends_a_loop(context: *const Context, procedure: OdinView) bool {
    assert(procedure.index() < context.front.node_count());

    const function = procedure.as_function() orelse return false;
    const returned = function.returns() orelse return false;
    return returns_end_with_bool(context.span_text(returned.span()));
}

fn group_ends_a_loop(types: *const OdinResolver, group: OdinView) ?bool {
    assert(group.kind() == .overloaded_procedure_declaration);

    var ending_count: u32 = 0;
    var member_count: u32 = 0;
    var members = group.children_of(.identifier_node);

    for (0..member_count_max) |_| {
        const member = members.next() orelse break;
        if (member.index() == group.child_first().?.index()) continue;

        const procedure = declared_by(types, member) orelse return null;
        if (procedure.kind() == .overloaded_procedure_declaration) return null;

        member_count += 1;

        if (ends_a_loop(types.context, procedure)) ending_count += 1;
    } else return null;

    if (ending_count == 0) return false;
    return if (ending_count == member_count) true else null;
}

fn procedure_called(types: *const OdinResolver, name: OdinView) ?OdinView {
    assert(name.kind() == .identifier_node);

    const parent = name.parent() orelse return null;

    if (parent.kind() == .member_expression) return procedure_held(types, parent);
    if (parent.kind() != .call_expression) return null;

    const outer = parent.parent() orelse return null;

    switch (outer.kind()) {
        .member_expression, .selector_call_expression => {},
        else => return declared_by(types, name),
    }

    const receiver = outer.child_first() orelse return null;
    if (receiver.index() == parent.index()) return declared_by(types, name);
    return procedure_in(types, &.{ .name = name, .receiver = receiver });
}

fn procedure_held(types: *const OdinResolver, member: OdinView) ?OdinView {
    assert(member.kind() == .member_expression);

    const receiver = member.child_first() orelse return null;
    const name = member.children().last() orelse return null;
    if (name.kind() != .identifier_node) return null;
    if (name.index() == receiver.index()) return null;
    return procedure_in(types, &.{ .name = name, .receiver = receiver });
}

fn procedure_in(
    types: *const OdinResolver,
    selected: *const struct { name: OdinView, receiver: OdinView },
) ?OdinView {
    assert(selected.name.kind() == .identifier_node);
    assert(selected.name.index() != selected.receiver.index());

    const held = switch (types.operand_of(selected.receiver)) {
        .typed => |typed| typed,
        .unknown, .untyped => return null,
    };

    const field = types.field_selected(&held, selected.name.span()) orelse return null;
    return types.procedure_spelled(field.typed);
}

fn walks_a_sequence(context: *const Context, called: *const Called) bool {
    assert(called.loop < called.separator);
    assert(called.separator < context.tokens.len);

    if (context.significant_before(called.loop)) |before| {
        if (std.mem.eql(u8, context.text(context.tokens[before]), reverse_tag)) return true;
    }

    for (context.tokens[called.loop..called.separator]) |token| {
        if (token.is_punctuation(.ampersand)) return true;
    }

    return false;
}
