const std = @import("std");
const scylla = @import("scylla");
const Context = @import("../context.zig");
const assert = std.debug.assert;
const JavascriptKind = scylla.javascript.Kind;
const JsView = scylla.javascript.View;
const View = scylla.View;
const template_lookbehind_max: u32 = 256;
const python_triple_quotes = [_][]const u8{ "\"\"\"", "'''" };

pub fn admits_one_literal(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .string);

    return switch (context.front.language) {
        .css, .markup => true,
        .go => is_go_import_or_tag(context, index),
        .javascript, .typescript => is_script_position(context, index),
        .odin => is_odin_import_or_tag(context, index),
        .python, .rust => false,
        .zig => is_zig_position(context, index),
    };
}

pub fn is_a_docstring(context: *const Context, index: u32) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);

    for (python_triple_quotes) |quotes| {
        if (std.mem.find(u8, text[0..@min(text.len, quotes.len + 2)], quotes) == null) continue;

        const held = literal_at(context, index) orelse return false;
        const parent = held.parent() orelse return false;

        return parent.python.kind() == .expr;
    }

    return false;
}

fn literal_at(context: *const Context, index: u32) ?View {
    assert(index < context.tokens.len);

    const held = context.view_at(.value, context.tokens[index].offset) orelse return null;

    assert(held.span().offset == context.tokens[index].offset);

    return held;
}

fn follows(context: *const Context, index: u32, text: []const u8) bool {
    assert(index < context.tokens.len);
    assert(text.len > 0);

    const before = context.significant_before(index) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[before]), text);
}

fn is_go_import_or_tag(context: *const Context, index: u32) bool {
    assert(context.front.language == .go);
    assert(index < context.tokens.len);

    const held = literal_at(context, index) orelse return false;
    const parent = held.parent() orelse return false;

    return switch (parent.go.kind()) {
        .field, .import_spec => true,
        else => false,
    };
}

fn is_odin_import_or_tag(context: *const Context, index: u32) bool {
    assert(context.front.language == .odin);
    assert(index < context.tokens.len);

    const held = literal_at(context, index) orelse return false;
    const parent = held.parent() orelse return false;

    return switch (parent.odin.kind()) {
        .field, .foreign_block, .import_declaration => true,
        else => false,
    };
}

fn is_zig_position(context: *const Context, index: u32) bool {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);

    if (follows(context, index, "extern")) return true;
    if (follows(context, index, "test")) return true;
    if (!follows(context, index, "(")) return false;

    const open = context.significant_before(index) orelse return false;

    return follows(context, open, "@import");
}

fn is_script_position(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.end() <= context.source.len);

    if (context.inside(.type, token.offset)) return true;
    if (token.exact_kind(JavascriptKind) != .string) return is_tagged_template(context, index);

    const held = literal_at(context, index) orelse return false;
    const parent = held.javascript.parent() orelse return false;

    return switch (parent.kind()) {
        .arguments => is_module_request(context, parent),
        .enum_body,
        .export_specifier,
        .expression_statement,
        .import_attribute,
        .import_require_clause,
        .import_specifier,
        .import_statement,
        .internal_module,
        .module,
        .namespace_export,
        => true,
        .abstract_method_signature,
        .enum_assignment,
        .field_definition,
        .method_definition,
        .method_signature,
        .pair,
        .pair_pattern,
        .property_signature,
        .public_field_definition,
        => blk: {
            if (fills_an_import_attribute(parent)) break :blk true;
            if (follows(context, index, ":")) break :blk false;

            break :blk !follows(context, index, "=");
        },
        .export_statement => follows(context, index, "from"),
        else => false,
    };
}

fn fills_an_import_attribute(pair: JsView) bool {
    assert(pair.index() < pair.node_count());

    if (pair.kind() != .pair) return false;

    const object = pair.parent() orelse return false;

    assert(object.index() < pair.index());

    const holder = object.parent() orelse return false;

    return holder.kind() == .import_attribute;
}

fn is_module_request(context: *const Context, arguments: JsView) bool {
    assert(arguments.kind() == .arguments);
    assert(arguments.span().end() <= context.source.len);

    const call = arguments.parent() orelse return false;
    if (call.kind() != .call_expression) return false;

    const callee = call.child_first() orelse return false;
    const text = context.span_text(callee.span());
    if (std.mem.eql(u8, text, "import")) return true;
    if (!std.mem.eql(u8, text, "require")) return false;

    return context.front.bindings().reference_bound_named(callee.span()) == null;
}

fn is_tagged_template(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const first = index - @min(index, template_lookbehind_max);
    var depth: u32 = 0;

    for (0..index - first) |step| {
        const position = index - 1 - @as(u32, @intCast(step));
        const kind = context.tokens[position].exact_kind(JavascriptKind) orelse continue;

        assert(position < index);

        switch (kind) {
            .template_end => depth += 1,
            .template_start => {
                if (depth == 0) {
                    const before = context.significant_before(position) orelse return false;

                    return context.tokens[before].ends_a_value();
                }

                depth -= 1;
            },
            else => {},
        }
    }

    return false;
}
