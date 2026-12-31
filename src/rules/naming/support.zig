const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_signatures = @import("go_signatures.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("../declarations.zig");
const GoView = scylla.go.View;
const Span = scylla.Span;
const ZigView = scylla.zig.View;

pub const Collapsed = struct {
    prefix: []const u8,
    start: u32,
};

pub const Reach = enum { nothing, part, whole };
const alias_depth_max: u32 = 16;
const comparison_operators = [_][]const u8{ "!=", "!==", "<=", "==", "===", ">=" };
const declaring_depth_max: u32 = 2;
const import_builtin = "@import";
const guard_depth_max: u32 = 3;
const shorthand_depth_max: u32 = 8;
const statement_lookbehind_max: u32 = 64;

pub fn assigns(operator: []const u8) bool {
    if (!std.mem.endsWith(u8, operator, "=")) return false;

    const compares = scan.word_in(&comparison_operators, operator);

    if (compares) {
        assert(operator.len >= 2);
        assert(operator.len <= 3);
    }

    return !compares;
}

pub fn collapsed_shorthand(
    context: *const Context,
    name: Span,
    rendered: []const u8,
) ?Collapsed {
    assert(name.end() <= context.source.len);
    assert(rendered.len > 0);

    const held = context.view_at(.name, name.offset) orelse return null;

    return switch (held) {
        .javascript => |node| js_collapsed_shorthand(context, node, name, rendered),
        .rust => |node| rust_collapsed_shorthand(context, node, name, rendered),
        .go, .odin, .python, .zig => null,
    };
}

pub fn go_dictated(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(declaration.node.index() < declaration.node.node_count());

    if (declaration.parameter) return false;

    const node = declaration.node.go;

    const signature = if (declaration.field)
        go_member_signature(node) orelse return false
    else if (declaration.kind == .function)
        go_method_signature(node) orelse return false
    else
        return false;

    return go_signatures.is_fixed(context, name, signature);
}

pub fn go_duplicate_guard_binding(
    context: *const Context,
    declarations: *const Declarations,
    declaration: *const Declaration,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .go) return false;
    if (declaration.field) return false;
    if (declarations.binding_index == 0) return false;

    const index_current = declarations.binding_index - 1;
    const bindings = context.front.bindings();
    if (index_current >= bindings.count()) return false;

    const current = bindings.at(index_current);
    const offset = context.tokens[declaration.token].offset;
    if (current.name.offset != offset) return false;
    if (!go_guards_a_type_switch(context, current.node)) return false;

    for (0..index_current) |position| {
        const earlier = bindings.at(@intCast(position));

        if (earlier.node == current.node) {
            if (std.meta.eql(earlier.name, current.name)) return true;
        }
    }

    return false;
}

fn go_member_signature(node: GoView) ?GoView {
    assert(node.index() > 0);

    const field = if (node.kind() == .field) node else node.parent() orelse return null;
    if (field.kind() != .field) return null;

    const list = field.parent() orelse return null;
    const holder = list.parent() orelse return null;
    if (holder.kind() != .interface_type) return null;

    const signature = field.as_field().?.type_of() orelse return null;

    return if (signature.kind() == .func_type) signature else null;
}

fn go_method_signature(node: GoView) ?GoView {
    assert(node.index() > 0);

    var current = node;

    const function = for (0..declaring_depth_max) |_| {
        if (current.as_function()) |held| break held;

        current = current.parent() orelse return null;
    } else return null;

    if (function.receiver() == null) return null;
    return function.signature();
}

fn go_guards_a_type_switch(context: *const Context, node: u32) bool {
    assert(context.front.language == .go);
    assert(node < context.front.node_count());

    var current: ?scylla.View = context.view(node);

    for (0..guard_depth_max) |_| {
        const held = current orelse return false;
        if (held.go.kind() == .type_switch_stmt) return true;

        current = held.parent();
    }

    return false;
}

pub fn opens_a_statement(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..statement_lookbehind_max) |_| {
        if (cursor == 0) return true;

        cursor -= 1;

        const token = context.tokens[cursor];

        switch (token.kind) {
            .comment => continue,
            .block_end, .block_start, .newline => return true,
            .keyword => |keyword| return switch (keyword) {
                .constant, .declare, .mutable => false,
                else => true,
            },
            .punctuation => |punctuation| return punctuation == .semicolon,
            else => return false,
        }
    }

    return false;
}

pub fn visible_from(context: *const Context, binding: u32) u32 {
    assert(binding < context.front.bindings().count());

    const from = switch (context.front.bindings()) {
        .empty => 0,
        inline else => |semantic| semantic.at(binding).from,
    };

    assert(from <= context.source.len);

    return from;
}

pub fn zig_for_capture_index_at(context: *const Context, node: ZigView, target: u32) ?u32 {
    assert(node.kind() == .@"for");
    assert(target < context.source.len);

    var positions = node.positions();
    var inside = false;
    var index: u32 = 0;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const kind = node.token_kind(position);

        if (kind == .pipe) {
            if (inside) return null;

            inside = true;

            continue;
        }

        if (!inside) continue;
        if (kind == .comma) index += 1;

        if (kind == .identifier) {
            if (context.front_token(position).offset == target) {
                assert(index < position);

                return index;
            }
        }
    }

    return null;
}

pub fn zig_expression_yields_struct_fields(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    var current = zig_unwrap_expression(initial);

    for (0..alias_depth_max) |_| {
        switch (current.kind()) {
            .field_access => {
                const tail = current.positions_of(.identifier).last() orelse return false;
                const field_name = zig_unquote_identifier(context.front_text(tail));

                return std.mem.eql(u8, field_name, "fields") or
                    std.mem.eql(u8, field_name, "params");
            },
            .call => return zig_call_is_std_meta_fields(context, current),
            .identifier_node => {
                current = zig_const_initializer_of(context, current) orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn rust_collapsed_shorthand(
    context: *const Context,
    node: scylla.rust.View,
    name: Span,
    rendered: []const u8,
) ?Collapsed {
    assert(name.end() <= context.source.len);
    assert(rendered.len > 0);

    var current = node;
    var pattern: ?scylla.rust.View = null;

    if (node.kind() == .pat_ident) {
        if (node.token_first(.at) != null) return null;

        pattern = node;
    }

    for (0..shorthand_depth_max) |_| {
        const above = current.parent() orelse return null;

        switch (above.kind()) {
            .ident => {
                if (above.span().offset != name.offset) return null;
                if (above.span().end() != name.end()) return null;

                current = above;
            },
            .pat_ident => {
                if (above.token_first(.at) != null) return null;

                pattern = above;
                current = above;
            },
            .expr_path, .path, .path_segment => {
                if (pattern != null) return null;
                if (above.span().offset != name.offset) return null;
                if (above.span().end() != name.end()) return null;

                current = above;
            },
            .field_pat => {
                const binding_pattern = pattern orelse return null;

                return rust_collapsed_field(context, above, &.{
                    .name = name,
                    .prefix = context.source[binding_pattern.span().offset..name.offset],
                    .rendered = rendered,
                });
            },
            .field_value => {
                if (pattern != null) return null;

                return rust_collapsed_field(context, above, &.{
                    .name = name,
                    .prefix = "",
                    .rendered = rendered,
                });
            },
            else => return null,
        }
    }

    return null;
}

fn rust_collapsed_field(
    context: *const Context,
    field: scylla.rust.View,
    options: *const struct { name: Span, prefix: []const u8, rendered: []const u8 },
) ?Collapsed {
    assert(options.name.end() <= context.source.len);
    assert(options.rendered.len > 0);

    const field_ident = field.child_first_of(.ident) orelse return null;
    if (field_ident.span().end() >= options.name.offset) return null;
    if (!std.mem.eql(u8, field_ident.text(context.source), options.rendered)) return null;

    if (has_comment_between(context, .{
        .end = options.name.offset,
        .start = field_ident.span().end(),
    })) return null;

    return .{ .prefix = options.prefix, .start = field_ident.span().offset };
}

fn js_collapsed_shorthand(
    context: *const Context,
    node: scylla.javascript.View,
    name: Span,
    rendered: []const u8,
) ?Collapsed {
    assert(name.end() <= context.source.len);
    assert(rendered.len > 0);

    if (node.kind() != .identifier_node) return null;

    var current = node;

    if (current.parent()) |above| {
        if (above.kind() == .assignment_pattern) {
            const first = above.child_first() orelse return null;
            if (first.index() != current.index()) return null;

            current = above;
        }
    }

    const pair = current.parent() orelse return null;

    switch (pair.kind()) {
        .pair, .pair_pattern => {},
        else => return null,
    }

    const key = pair.child_first() orelse return null;
    if (key.index() == current.index()) return null;
    if (key.kind() != .property_identifier) return null;
    if (key.span().end() >= name.offset) return null;
    if (!std.mem.eql(u8, key.text(context.source), rendered)) return null;

    if (has_comment_between(context, .{ .end = name.offset, .start = key.span().end() })) {
        return null;
    }

    return .{ .prefix = "", .start = key.span().offset };
}

fn has_comment_between(context: *const Context, bounds: struct { end: u32, start: u32 }) bool {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= context.source.len);

    const first = context.lexer_index_from(bounds.start);
    const last = @min(context.lexer_index_from(bounds.end), context.tokens.len);

    for (context.tokens[first..last]) |token| {
        if (token.kind == .comment) return true;
    }

    return false;
}

fn zig_call_is_std_meta_fields(context: *const Context, call: ZigView) bool {
    assert(call.kind() == .call);
    assert(context.front.language == .zig);

    const held = call.as_call() orelse return false;
    var current = zig_unwrap_expression(held.callee() orelse return false);

    for (0..alias_depth_max) |_| {
        switch (current.kind()) {
            .field_access => {
                const tail = current.positions_of(.identifier).last() orelse return false;
                const member = zig_unquote_identifier(context.front_text(tail));
                if (!std.mem.eql(u8, member, "fields")) return false;

                const receiver = current.child_first() orelse return false;

                return zig_expression_is_std_meta(context, receiver);
            },
            .identifier_node => {
                current = zig_const_initializer_of(context, current) orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn zig_expression_is_std_meta(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    var current = zig_unwrap_expression(initial);

    for (0..alias_depth_max) |_| {
        switch (current.kind()) {
            .field_access => {
                const tail = current.positions_of(.identifier).last() orelse return false;
                const member = zig_unquote_identifier(context.front_text(tail));
                if (!std.mem.eql(u8, member, "meta")) return false;

                const receiver = current.child_first() orelse return false;

                return zig_expression_is_std(context, receiver);
            },
            .identifier_node => {
                current = zig_const_initializer_of(context, current) orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn zig_expression_is_std(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    var current = zig_unwrap_expression(initial);

    for (0..alias_depth_max) |_| {
        switch (current.kind()) {
            .builtin_call => {
                const builtin = current.token_first(.builtin) orelse return false;
                if (!std.mem.eql(u8, context.front_text(builtin), import_builtin)) return false;

                const argument = current.child_first_of(.string_literal) orelse return false;

                return std.mem.eql(u8, argument.text(context.source), "\"std\"");
            },
            .identifier_node => {
                if (zig_const_initializer_of(context, current)) |next| {
                    current = next;

                    continue;
                }

                return std.mem.eql(u8, current.text(context.source), "std");
            },
            else => return false,
        }
    }

    return false;
}

fn zig_const_initializer_of(context: *const Context, identifier: ZigView) ?ZigView {
    assert(identifier.kind() == .identifier_node);
    assert(context.front.language == .zig);

    const bound = zig_resolved_binding(context, identifier.span()) orelse return null;
    const binding = context.front.bindings().at(bound);

    if (binding.class != .constant) {
        if (binding.class != .local) return null;
    }

    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).declaring_of().zig;
    if (node.kind() != .var_decl) return null;

    const held = node.as_declaration() orelse return null;
    if (held.is_mutable()) return null;

    const value = held.value() orelse return null;

    return zig_unwrap_expression(value);
}

fn zig_resolved_binding(context: *const Context, name: Span) ?u32 {
    assert(name.end() <= context.source.len);
    assert(context.front.language == .zig);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        else => null,
    };
}

fn zig_unwrap_expression(initial: ZigView) ZigView {
    assert(initial.span().offset <= initial.span().end());

    var current = initial;

    for (0..alias_depth_max) |_| {
        switch (current.kind()) {
            .@"comptime", .grouped_expression => {
                current = current.child_first() orelse return current;
            },
            else => return current,
        }
    }

    return current;
}

fn zig_unquote_identifier(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 4) return text;
    if (!std.mem.startsWith(u8, text, "@\"")) return text;
    if (text[text.len - 1] != '"') return text;
    return text[2 .. text.len - 1];
}
