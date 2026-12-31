const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const BlockSite = assert_return_value.BlockSite;
const Context = @import("../context.zig");
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const address_operator = "&";

pub fn restates_a_bound(
    context: *const Context,
    options: BlockSite,
    name: Token,
    written_at: u32,
) bool {
    assert(options.block.category() == .block);
    assert(name.kind == .identifier);
    assert(written_at < name.offset);

    const binding = binding_of(context, name.span()) orelse return false;

    const declared = declaration_at(context, .{
        .binding = binding,
        .written_at = written_at,
    }) orelse return false;

    const write = assert_return_value.write_to_name(
        context,
        declared,
        context.text(name),
    ) orelse return false;

    if (!write.declares) return false;
    if (is_written_again(context, binding, declared)) return false;

    if (!assert_return_value.executes_before_site(
        &.{ .block = options.block, .node = declared },
        options.site.span(),
    )) return false;

    return assert_return_value.restates_a_bound(
        context,
        .{ .block = options.block, .site = declared },
        assert_return_value.returned_value(context, write.value),
        .{ .before = written_at },
    );
}

pub fn binding_of(context: *const Context, name: Span) ?u32 {
    assert(name.length > 0);
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |binding| binding,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

pub fn declaration_at(
    context: *const Context,
    options: struct { binding: u32, written_at: u32 },
) ?View {
    const bindings = context.front.bindings();

    assert(options.binding < bindings.count());
    assert(options.written_at < context.source.len);

    const declared = bindings.at(options.binding);
    if (declared.node >= context.front.node_count()) return null;

    var current = context.view(declared.node);

    for (0..scylla.limits.parse_depth_max) |_| {
        if (current.span().offset < options.written_at) return null;

        if (current.span().offset == options.written_at) {
            if (holds_a_value(current)) return current;
        }

        current = current.parent() orelse return null;
    }

    return null;
}

fn holds_a_value(node: View) bool {
    assert(node.index() < node.node_count());

    return switch (node.category()) {
        .assignment => true,
        .declaration => {
            const declaration = node.as_declaration() orelse return false;
            return declaration.value() != null;
        },
        else => false,
    };
}

pub fn is_written_again(context: *const Context, binding: u32, declared: View) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());
    assert(declared.span().contains(bindings.at(binding).name.offset));

    if (declared.as_declaration()) |declaration| {
        if (!declaration.is_mutable()) return false;
        if (declared == .rust) return true;
    }

    const held = bindings.at(binding);
    const name = context.mangled_text(held.name);

    if (bindings.binding_older(binding, &.{ .name = name, .source = context.source }) != null) {
        return true;
    }

    const newest = bindings.binding_newest(held.scope, &.{
        .name = name,
        .source = context.source,
    });

    if (newest != binding) return true;

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (reference.is_store) return true;
        if (is_addressed(context, reference.name)) return true;
    }

    return false;
}

fn is_addressed(context: *const Context, name: Span) bool {
    assert(name.length > 0);
    assert(name.end() <= context.source.len);

    switch (context.front.language) {
        .go, .odin, .zig => {},
        .css, .javascript, .markup, .python, .rust, .typescript => return false,
    }

    const index = context.lexer_index_from(name.offset);
    if (index == 0) return false;
    return std.mem.eql(u8, context.text(context.tokens[index - 1]), address_operator);
}
