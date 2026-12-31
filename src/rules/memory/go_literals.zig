const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_types = @import("../go_types.zig");
const go_values = @import("../go_values.zig");
const writes = @import("../assertion.zig").writes;
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const nest_depth_max: u32 = 64;

pub fn allocates(context: *const Context, index: u32) bool {
    assert(context.front.language == .go);
    assert(index < context.tokens.len);

    if (context.tokens[index].kind != .block_start) return false;

    const owner = writes.owner_at(context, context.tokens[index].offset) orelse return false;
    if (owner.go.kind() != .composite_lit) return false;
    if (!lives_on_the_heap(context, owner.go)) return false;

    var literal = owner.go;

    for (0..nest_depth_max) |_| {
        literal = literal_around(literal) orelse return true;

        if (lives_on_the_heap(context, literal)) return false;
    }

    return false;
}

fn is_addressed(literal: GoView) bool {
    assert(literal.kind() == .composite_lit);

    var current = literal;

    for (0..nest_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .paren_expr => current = parent,
            .unary_expr => return parent.token_kind(parent.token_start()) == .ampersand,
            else => return false,
        }
    }

    return false;
}

fn literal_around(literal: GoView) ?GoView {
    assert(literal.kind() == .composite_lit);

    if (literal.token_kind(literal.token_start()) != .brace_open) return null;

    const parent = literal.parent() orelse return null;
    if (parent.kind() == .composite_lit) return parent;
    if (parent.kind() != .key_value_expr) return null;
    return parent.parent();
}

fn lives_on_the_heap(context: *const Context, literal: GoView) bool {
    assert(literal.kind() == .composite_lit);
    assert(literal.index() < context.front.node_count());

    if (is_addressed(literal)) return true;

    const held = go_values.type_of(context, literal) orelse return false;
    if (held.pointer_count > 0) return true;

    const plain = go_types.underlying(context, &held) orelse return false;
    const shape = go_types.shaped(&plain) orelse return false;

    return switch (shape.kind()) {
        .array_type => go_types.array_length(shape) == null,
        .map_type => true,
        else => false,
    };
}

test {
    _ = @import("go_literals_test.zig");
}
