const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const source_declarations = @import("source_declarations.zig");
const source_values = @import("source_values.zig");
const Context = @import("../context.zig");
const View = scylla.View;

pub const Access = struct {
    literal: View,
    member: View,
};

pub const Key = struct {
    is_a_string: bool,
    text: []const u8,

    pub fn equals(key: *const Key, other: *const Key) bool {
        return key.is_a_string == other.is_a_string and std.mem.eql(u8, key.text, other.text);
    }

    fn named(text: []const u8) Key {
        return .{ .is_a_string = true, .text = std.mem.trim(u8, text, quotes) };
    }

    fn spelled(text: []const u8) Key {
        assert(text.len <= std.math.maxInt(u32));

        const is_quoted = text.len > 0 and std.mem.findScalar(u8, quotes, text[0]) != null;

        return if (is_quoted) .named(text) else .{ .is_a_string = false, .text = text };
    }
};

pub const Property = union(enum) {
    spread: View,
    unknown,
    value: View,
};

const argument_count_max: u32 = 16;
const property_count_max: u32 = 64;
const quotes = "\"'";
const receiver_word = "this";
const spread_mark = "**";
const token_count_max: u32 = 64;

pub fn builds_alone(context: *const Context, construction: View) bool {
    assert(construction.index() < context.front.node_count());
    assert(construction.token_end() <= context.tokens.len);

    const call = construction.as_call() orelse return !reaches_outside(context, construction);
    var arguments = call.arguments();

    for (0..argument_count_max) |_| {
        const argument = arguments.next() orelse return true;
        if (reaches_outside(context, argument)) return false;
    }

    return false;
}

pub fn key_of(context: *const Context, member: View) ?Key {
    assert(member.index() < context.front.node_count());
    assert(member.token_start() < member.token_end());

    const last = context.text(context.tokens[member.token_end() - 1]);

    switch (member) {
        .javascript => |held| switch (held.kind()) {
            .member_expression => return .named(last),
            .subscript_expression => {
                const name = member.children().last() orelse return null;
                if (name.javascript.kind() != .string_node) return null;
                return .named(name.text(context.source));
            },
            else => return null,
        },
        .python => |held| switch (held.kind()) {
            .attribute => return .spelled(last),
            .subscript => {
                const name = member.children().last() orelse return null;
                if (name.python.kind() != .constant) return null;
                return .spelled(name.text(context.source));
            },
            else => return null,
        },
        .go, .odin => switch (source_values.value_of(context, member)) {
            .member => |held| {
                const name = member.children().last() orelse return null;
                const is_named = !held.indexed or source_values.value_of(context, name) == .fresh;

                return if (is_named) .spelled(name.text(context.source)) else null;
            },
            else => return null,
        },
        .rust, .zig => return null,
    }
}

pub fn property_of(context: *const Context, access: *const Access) Property {
    const literal = access.literal;

    assert(literal.index() < context.front.node_count());
    assert(access.member.index() < context.front.node_count());

    const key = key_of(context, access.member) orelse return .unknown;

    return switch (literal) {
        .javascript => |held| if (held.kind() == .object)
            script_property(context, literal, &key)
        else
            .unknown,
        .python => |held| if (held.kind() == .dict)
            python_property(context, literal, &key)
        else
            .unknown,
        .go, .odin, .rust, .zig => .unknown,
    };
}

fn names_a_value(context: *const Context, offset: u32) bool {
    const bindings = context.front.bindings();

    assert(offset < context.source.len);
    assert(context.front.language != .rust);

    const found = context.reference_at(offset) orelse return false;

    const has_types = switch (context.front.language) {
        .go, .odin => true,
        else => false,
    };

    if (!has_types) return true;

    return switch (bindings.reference_at(found).resolution) {
        .bound => |binding| bindings.at(binding).class != .type,
        .builtin => false,
        .external, .maybe, .unresolved => true,
    };
}

fn property_value(property: View) Property {
    assert(property.index() < property.node_count());

    if (property.javascript.kind() != .pair) return .unknown;

    const value = property.children().last() orelse return .unknown;

    assert(source_values.child_at(property, 0) != null);

    return .{ .value = value };
}

fn python_property(context: *const Context, literal: View, key: *const Key) Property {
    assert(literal.python.kind() == .dict);
    assert(literal.index() < context.front.node_count());

    var children = literal.children();
    var found: ?Property = null;

    for (0..property_count_max) |_| {
        const child = children.next() orelse return found orelse .unknown;
        const before = context.significant_before(child.token_start()) orelse return .unknown;

        if (std.mem.eql(u8, context.text(context.tokens[before]), spread_mark)) {
            found = if (found == null) .{ .spread = child } else .unknown;

            continue;
        }

        const value = children.next() orelse return .unknown;

        if (child.python.kind() != .constant) {
            found = .unknown;
        } else if (key.equals(&.spelled(child.text(context.source)))) {
            found = .{ .value = value };
        } else {
            assert(value.index() > child.index());
        }
    }

    return .unknown;
}

fn reaches_outside(context: *const Context, argument: View) bool {
    assert(argument.token_start() < argument.token_end());
    assert(argument.token_end() <= context.tokens.len);

    if (argument.token_end() - argument.token_start() > token_count_max) return true;

    for (context.tokens[argument.token_start()..argument.token_end()]) |token| {
        if (names_a_value(context, token.offset)) return true;
        if (std.mem.eql(u8, context.text(token), receiver_word)) return true;
    }

    return false;
}

fn script_property(context: *const Context, literal: View, key: *const Key) Property {
    assert(literal.javascript.kind() == .object);
    assert(literal.index() < context.front.node_count());

    var children = literal.children();
    var found: ?Property = null;

    for (0..property_count_max) |_| {
        const child = children.next() orelse return found orelse .unknown;
        const named = child.child_first();

        if (source_declarations.is_spread(child)) {
            const source = named orelse return .unknown;

            found = if (found == null) .{ .spread = source } else .unknown;

            continue;
        }

        const name = named orelse child;

        if (name.javascript.kind() == .computed_property_name) {
            found = .unknown;
        } else if (key.equals(&.named(name.text(context.source)))) {
            found = property_value(child);
        } else {
            assert(name.index() >= child.index());
        }
    }

    return .unknown;
}
