const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value_generics = @import("assert_return_value_generics.zig");
const assert_return_value_javascript = @import("assert_return_value_javascript.zig");
const number_types = @import("number_types.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const Context = @import("../context.zig");
const Bindings = scylla.Front.Bindings;
const Domains = @import("parameter_domains.zig");
const Extent = NameUses.Extent;
const Function = scylla.View.Function;
const GoView = scylla.go.View;
const JsView = scylla.javascript.View;
const NameUses = @import("../name_uses.zig");
const OdinView = scylla.odin.View;
const PythonView = scylla.python.View;
const RustView = scylla.rust.View;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

pub const ResultSlot = struct {
    is_a_number: bool,
    name: ?[]const u8 = null,
    type_text: []const u8,
};

pub const ResultSlots = struct {
    count: u32 = 0,
    items: [result_slot_max]ResultSlot = undefined,

    pub fn has_named(slots: *const ResultSlots) bool {
        assert(slots.count <= result_slot_max);

        for (slots.items[0..slots.count]) |slot| {
            if (slot.name != null) return true;
        }

        return false;
    }

    pub fn ok_last(slots: *const ResultSlots) bool {
        assert(slots.count <= result_slot_max);

        if (slots.count < 2) return false;

        const name = slots.items[slots.count - 1].name orelse return false;

        return std.mem.eql(u8, name, "ok");
    }

    pub fn push(slots: *ResultSlots, slot: *const ResultSlot) void {
        assert(slots.count <= result_slot_max);
        assert(slot.type_text.len <= std.math.maxInt(u32));

        if (slots.count == result_slot_max) return;

        slots.items[slots.count] = slot.*;
        slots.count += 1;
    }

    pub fn slice(slots: *const ResultSlots) []const ResultSlot {
        assert(slots.count <= result_slot_max);

        return slots.items[0..slots.count];
    }
};

pub const OdinMixKind = enum {
    disallowed,
    mix,
    none,
    wrapping,
};

const OdinMixFlags = struct {
    disallowed: bool = false,
    has_large_const: bool = false,
    has_mul: bool = false,
    has_shift: bool = false,
    mix: bool = false,
    wrapping: bool = false,

    fn classify(flags: OdinMixFlags) OdinMixKind {
        if (flags.disallowed) return .disallowed;

        if (flags.has_mul) {
            if (flags.has_shift) {
                if (flags.has_large_const) return .mix;
            }
        }

        if (flags.mix) return .mix;
        if (flags.wrapping) return .wrapping;
        return .none;
    }
};

const alias_depth_max: u32 = 4;
const comparison_operators = [_][]const u8{ "!=", "<=", "==", ">=" };
const global_prefix = "globalThis.";
const group_depth_max: u32 = 8;
const hash_constant_min: u64 = 0x10000;
const odin_binders = [_][]const u8{ ":=", "=" };
const odin_disallowed_compound = [_][]const u8{ "%%=", "%=", "&=", "&~=", "/=", "|=" };
const odin_disallowed_operations = [_][]const u8{ "%", "%%", "&", "&~", "/" };
const odin_rotation_prefixes = [_][]const u8{ "rotate_left", "rotate_right" };
const odin_rotation_suffixes = [_][]const u8{ "rotl", "rotr" };
const odin_shift_operations = [_][]const u8{ "<<", ">>" };
const odin_wrapping_compound = [_][]const u8{ "*=", "+=", "-=", "<<=", ">>=" };
const odin_wrapping_operations = [_][]const u8{ "*", "+", "-" };
const promise_wrappers = [_][]const u8{ "Promise", "PromiseLike" };
const python_callable_names = [_][]const u8{"Callable"};

const python_string_methods = [_][]const u8{
    "capitalize",
    "casefold",
    "center",
    "expandtabs",
    "format",
    "format_map",
    "join",
    "ljust",
    "lower",
    "lstrip",
    "removeprefix",
    "removesuffix",
    "replace",
    "rjust",
    "rstrip",
    "strip",
    "swapcase",
    "title",
    "translate",
    "upper",
    "zfill",
};

const result_slot_max: u32 = 16;
const root_node: u32 = 0;
const rust_unreachable_path = [_][]const u8{ ":", "::", "core", "std" };

pub fn is_async_javascript_function(node: View) bool {
    assert(node.index() < node.node_count());

    if (node != .javascript) return false;
    return node.javascript.holds(.async_keyword);
}

pub fn typescript_unwrap_promise(raw: []const u8) ?[]const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    const text = scan.trim_ascii(raw);
    if (text.len < 4) return null;
    if (text[text.len - 1] != '>') return null;

    const open = std.mem.findScalar(u8, text, '<') orelse return null;
    if (open == 0) return null;

    const spelled = scan.trim_ascii(text[0..open]);
    const wrapper = std.mem.cutPrefix(u8, spelled, global_prefix) orelse spelled;
    if (!scan.word_in(&promise_wrappers, wrapper)) return null;
    if (!angles_wrap_tail(text[open..])) return null;

    const inner = scan.trim_ascii(text[open + 1 .. text.len - 1]);
    if (inner.len == 0) return null;

    assert(inner.len < text.len);

    return inner;
}

fn angles_wrap_tail(text: []const u8) bool {
    assert(text.len >= 2);
    assert(text[0] == '<');

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        if (byte == '<') {
            depth += 1;
        } else if (byte == '>') {
            if (index > 0) {
                if (text[index - 1] == '=') continue;
            }

            if (depth == 0) return false;

            depth -= 1;

            if (depth == 0) return index + 1 == text.len;
        } else {}
    }

    return false;
}

pub fn result_slots(context: *const Context, function: Function) ResultSlots {
    assert(function.view.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const returns = function.returns() orelse return .{};

    return switch (returns) {
        .go => |held| go_result_slots(context, held),
        .odin => |held| odin_result_slots(context, held),
        else => .{},
    };
}

fn go_result_slots(context: *const Context, list: GoView) ResultSlots {
    assert(context.front.language == .go);
    assert(list.span().end() <= context.source.len);

    var slots: ResultSlots = .{};

    if (list.kind() != .field_list) {
        const text = scan.trim_ascii(context.span_text(list.span()));

        if (text.len > 0) {
            slots.push(&.{
                .is_a_number = number_types.is_a_number(context, .{ .go = list }),
                .type_text = text,
            });
        }

        return slots;
    }

    var fields = list.children_of(.field);

    for (0..fields.remaining) |_| {
        const node = fields.next() orelse break;
        const field = node.as_field() orelse continue;
        const type_node = field.type_of() orelse continue;
        const type_text = scan.trim_ascii(context.span_text(type_node.span()));
        if (type_text.len == 0) continue;

        const is_a_number = number_types.is_a_number(context, .{ .go = type_node });
        var names = field.names();
        var named_count: u32 = 0;

        for (0..names.remaining) |_| {
            const name_node = names.next() orelse break;
            const name_text = scan.trim_ascii(context.span_text(name_node.span()));

            slots.push(&.{
                .is_a_number = is_a_number,
                .name = if (name_text.len > 0) name_text else null,
                .type_text = type_text,
            });
            named_count += 1;
        }

        if (named_count == 0) {
            slots.push(&.{ .is_a_number = is_a_number, .type_text = type_text });
        }
    }

    return slots;
}

fn odin_result_slots(context: *const Context, returns: OdinView) ResultSlots {
    assert(context.front.language == .odin);
    assert(returns.span().end() <= context.source.len);

    var slots: ResultSlots = .{};
    const tuple = odin_tuple_of(returns) orelse {
        const text = scan.trim_ascii(context.span_text(returns.span()));

        if (text.len > 0) {
            slots.push(&.{
                .is_a_number = number_types.is_a_number(context, .{ .odin = returns }),
                .type_text = text,
            });
        }

        return slots;
    };

    var pending: [result_slot_max][]const u8 = undefined;
    var pending_count: u32 = 0;
    var children = tuple.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .identifier_node => {
                if (pending_count < result_slot_max) {
                    pending[pending_count] = scan.trim_ascii(context.span_text(child.span()));
                    pending_count += 1;
                }
            },
            .named_type => {
                odin_push_named_type(context, child, pending[0..pending_count], &slots);
                pending_count = 0;
            },
            .default_type => {
                odin_push_default_type(context, child, &slots);
                pending_count = 0;
            },
            else => {
                const text = scan.trim_ascii(context.span_text(child.span()));

                if (text.len > 0) {
                    slots.push(&.{
                        .is_a_number = number_types.is_a_number(context, .{ .odin = child }),
                        .type_text = text,
                    });
                }

                pending_count = 0;
            },
        }
    }

    return slots;
}

fn odin_tuple_of(returns: OdinView) ?OdinView {
    assert(returns.index() < returns.tree.count());
    assert(returns.token_start() <= returns.token_end());

    if (returns.kind() == .tuple_type) return returns;
    return returns.child_first_of(.tuple_type);
}

fn odin_push_named_type(
    context: *const Context,
    node: OdinView,
    pending: []const []const u8,
    slots: *ResultSlots,
) void {
    assert(node.kind() == .named_type);
    assert(pending.len <= result_slot_max);

    const type_node = node.child_first_of(.type) orelse return;
    const type_text = scan.trim_ascii(context.span_text(type_node.span()));
    if (type_text.len == 0) return;

    const is_a_number = number_types.is_a_number(context, .{ .odin = type_node });

    for (pending) |held| {
        slots.push(&.{
            .is_a_number = is_a_number,
            .name = if (held.len > 0) held else null,
            .type_text = type_text,
        });
    }

    var children = node.children();
    var pushed: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.index() >= type_node.index()) break;
        if (child.kind() != .identifier_node) continue;

        const name = scan.trim_ascii(context.span_text(child.span()));

        slots.push(&.{
            .is_a_number = is_a_number,
            .name = if (name.len > 0) name else null,
            .type_text = type_text,
        });
        pushed += 1;
    }

    if (pushed == 0) {
        if (pending.len == 0) {
            slots.push(&.{ .is_a_number = is_a_number, .type_text = type_text });
        }
    }
}

fn odin_push_default_type(context: *const Context, node: OdinView, slots: *ResultSlots) void {
    assert(node.kind() == .default_type);
    assert(node.span().end() <= context.source.len);

    const ident = node.child_first_of(.identifier_node) orelse return;
    const name = scan.trim_ascii(context.span_text(ident.span()));
    const spelled = node.child_first_of(.type);

    const type_text = if (spelled) |held|
        scan.trim_ascii(context.span_text(held.span()))
    else
        odin_default_inferred_type(context, node);

    slots.push(&.{
        .is_a_number = if (spelled) |held|
            number_types.is_a_number(context, .{ .odin = held })
        else
            type_text.len > 0,
        .name = if (name.len > 0) name else null,
        .type_text = type_text,
    });
}

fn odin_default_inferred_type(context: *const Context, node: OdinView) []const u8 {
    assert(node.kind() == .default_type);
    assert(node.span().end() <= context.source.len);

    const last = node.children().last() orelse return "";

    return switch (last.kind()) {
        .float_node => "f64",
        .number_node => "int",
        else => "",
    };
}

pub fn aliased_type_extra(context: *const Context, name: []const u8) ?[]const u8 {
    assert(name.len <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (name.len == 0) return null;

    return switch (context.front.language) {
        .rust => rust_type_alias(context, name),
        else => null,
    };
}

fn rust_type_alias(context: *const Context, name: []const u8) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(name.len > 0);

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = root_node },
    });

    for (0..context.front.node_count()) |_| {
        const held = declarations.next() orelse break;
        if (held != .rust) continue;
        if (held.rust.kind() != .item_type) continue;

        assert(held.parent().?.category() == .file);

        if (rust_item_type_value(context, held.rust, name)) |value| return value;
    }

    return null;
}

fn rust_item_type_value(context: *const Context, item: RustView, name: []const u8) ?[]const u8 {
    assert(item.kind() == .item_type);
    assert(name.len > 0);

    const ident = item.child_first_of(.ident) orelse return null;
    if (!std.mem.eql(u8, context.span_text(ident.span()), name)) return null;
    if (item.child_first_of(.generics) != null) return null;

    const equal = item.token_first(.equal) orelse return null;
    var children = item.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() <= equal) continue;

        const text = scan.trim_ascii(context.span_text(child.span()));
        if (text.len == 0) return null;
        if (std.mem.eql(u8, text, name)) return null;
        return text;
    }

    return null;
}

pub fn bound_lambda_return_type(context: *const Context, node: View) ?[]const u8 {
    assert(node.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const is_bound = node.category() == .lambda or support.is_anonymous_function_expression(node);
    if (!is_bound) return null;

    return switch (context.front.language) {
        .typescript => typescript_bound_return_type(context, node),
        .python => python_bound_return_type(context, node),
        .rust => rust_bound_return_type(context, node),
        else => null,
    };
}

fn typescript_bound_return_type(context: *const Context, node: View) ?[]const u8 {
    assert(context.front.language == .typescript);
    assert(node == .javascript);

    const unwrapped = support.unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return null;
    if (parent != .javascript) return null;

    const annotation = typescript_binding_annotation(parent.javascript, unwrapped.span()) orelse
        return null;
    const raw = scan.trim_ascii(context.span_text(annotation.span()));
    var text = if (std.mem.startsWith(u8, raw, ":")) scan.trim_ascii(raw[1..]) else raw;
    var aliases: [alias_depth_max + 1]assert_return_value_generics.Alias = undefined;

    for (0..alias_depth_max + 1) |depth| {
        text = unwrap_parens_text(text);
        if (text.len == 0) return null;

        if (typescript_arrow_return(text)) |result| {
            return assert_return_value_generics.substituted(aliases[0..depth], result);
        }

        aliases[depth] = assert_return_value_generics.alias_of(context, text) orelse return null;
        text = aliases[depth].value;
    }

    return null;
}

fn typescript_binding_annotation(parent: JsView, value_span: Span) ?JsView {
    assert(parent.index() < parent.node_count());
    assert(value_span.length > 0);

    switch (parent.kind()) {
        .variable_declarator => {
            const declarator = parent.as_declarator() orelse return null;
            const value = declarator.value() orelse return null;
            if (!std.meta.eql(value.span(), value_span)) return null;
            return parent.child_first_of(.type_annotation);
        },
        .field_definition, .public_field_definition => {
            const wrapped: View = .{ .javascript = parent };
            const field = wrapped.as_field() orelse return null;
            const value = field.value() orelse return null;
            if (!std.meta.eql(value.span(), value_span)) return null;
            return parent.child_first_of(.type_annotation);
        },
        else => return null,
    }
}

fn typescript_arrow_return(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var paren_depth: u32 = 0;
    var angle_depth: u32 = 0;

    for (text, 0..) |byte, index| {
        if (is_fat_arrow_at(text, index)) {
            if (paren_depth == 0) {
                if (angle_depth == 0) {
                    const rest = scan.trim_ascii(text[index + 2 ..]);
                    return if (rest.len > 0) rest else null;
                }
            }

            continue;
        }

        switch (byte) {
            '(', '[', '{' => paren_depth += 1,
            ')', ']', '}' => paren_depth -|= 1,
            '<' => if (paren_depth == 0) {
                angle_depth += 1;
            },
            '>' => if (paren_depth == 0) {
                if (index == 0) {
                    angle_depth -|= 1;
                } else if (text[index - 1] == '=') {} else {
                    angle_depth -|= 1;
                }
            },
            else => {},
        }
    }

    return null;
}

fn is_fat_arrow_at(text: []const u8, index: usize) bool {
    assert(index < text.len);
    assert(text.len <= std.math.maxInt(u32));

    if (text[index] != '=') return false;
    if (index + 1 >= text.len) return false;
    return text[index + 1] == '>';
}

fn python_bound_return_type(context: *const Context, node: View) ?[]const u8 {
    assert(context.front.language == .python);
    assert(node == .python);

    const unwrapped = support.unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return null;
    if (parent != .python) return null;

    const assign = parent.python.as_assign() orelse return null;
    if (assign.kind() != .ann_assign) return null;

    const value = assign.value() orelse return null;
    if (!std.meta.eql(value.span(), unwrapped.span())) return null;

    const annotation = assign.annotation() orelse return null;
    var text = scan.trim_ascii(context.span_text(annotation.span()));
    var aliases: [alias_depth_max + 1]assert_return_value_generics.Alias = undefined;

    for (0..alias_depth_max + 1) |depth| {
        text = unquote_and_unwrap(text);
        if (text.len == 0) return null;

        if (python_callable_return(context, text)) |result| {
            return assert_return_value_generics.substituted(aliases[0..depth], result);
        }

        aliases[depth] = assert_return_value_generics.alias_of(context, text) orelse return null;
        text = aliases[depth].value;
    }

    return null;
}

fn python_callable_return(context: *const Context, raw: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(raw.len <= context.source.len);

    var text = raw;

    for (0..group_depth_max) |_| {
        text = unquote_and_unwrap(text);
        if (text.len < 4) return null;
        if (text[text.len - 1] != ']') return null;

        const open = std.mem.findScalar(u8, text, '[') orelse return null;
        if (open == 0) return null;

        const head = scan.trim_ascii(text[0..open]);
        const inner = scan.trim_ascii(text[open + 1 .. text.len - 1]);
        if (inner.len == 0) return null;

        const suffix = if (std.mem.findScalarLast(u8, head, '.')) |dot| head[dot + 1 ..] else head;

        if (std.mem.eql(u8, suffix, "Optional")) {
            text = inner;

            continue;
        }

        if (!python_names_callable(context, head)) return null;

        return split_second_argument(inner);
    }

    return null;
}

fn python_names_callable(context: *const Context, head: []const u8) bool {
    assert(context.front.language == .python);
    assert(head.len <= context.source.len);

    const suffix = if (std.mem.findScalarLast(u8, head, '.')) |dot| head[dot + 1 ..] else head;
    if (scan.word_in(&python_callable_names, suffix)) return true;

    if (head.len == 0) return false;

    const bindings = context.front.bindings();
    var namesakes = context.names().bindings_named(head);

    for (0..bindings.count()) |_| {
        const binding = bindings.at(namesakes.next() orelse return false);
        if (binding.scope != 0) continue;
        if (binding.class != .import) continue;
        if (!std.mem.eql(u8, context.span_text(binding.name), head)) continue;
        if (binding.node >= context.front.node_count()) continue;

        const alias_view = context.view(binding.node);
        if (alias_view != .python) continue;
        if (alias_view.python.kind() != .alias) continue;

        const first = alias_view.python.token_first(.identifier) orelse continue;

        return std.mem.eql(u8, context.front_text(first), "Callable");
    }

    return false;
}

fn split_second_argument(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var quote: u8 = 0;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 0) {
                const rest = scan.trim_ascii(text[index + 1 ..]);
                return if (rest.len > 0) rest else null;
            },
            else => {},
        }
    }

    return null;
}

fn python_file_alias(context: *const Context, name: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(name.len > 0);

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = root_node },
    });

    for (0..context.front.node_count()) |_| {
        const held = declarations.next() orelse break;

        assert(held.parent().?.category() == .file);

        if (held == .python) {
            if (held.python.kind() == .type_alias) {
                const alias_name = held.python.child_first_of(.name_node) orelse continue;
                if (!std.mem.eql(u8, context.span_text(alias_name.span()), name)) continue;

                const value = held.python.children().last() orelse return null;
                if (value.index() <= alias_name.index()) return null;

                const text = scan.trim_ascii(context.span_text(value.span()));
                if (text.len == 0) return null;
                if (std.mem.eql(u8, text, name)) return null;
                return text;
            }
        }

        const declaration = held.as_declaration() orelse continue;
        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const value = declaration.value() orelse return null;
        const text = scan.trim_ascii(context.span_text(value.span()));
        if (text.len == 0) return null;
        if (std.mem.eql(u8, text, name)) return null;
        return text;
    }

    return null;
}

fn rust_bound_return_type(context: *const Context, node: View) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(node == .rust);

    const unwrapped = support.unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return null;
    if (parent != .rust) return null;

    const declaration = parent.as_declaration() orelse return null;
    const value = declaration.value() orelse return null;
    if (!std.meta.eql(value.span(), unwrapped.span())) return null;

    const type_node = declaration.type_of() orelse return null;
    var text = scan.trim_ascii(context.span_text(type_node.span()));

    for (0..alias_depth_max + 1) |_| {
        text = unwrap_parens_text(text);
        if (text.len == 0) return null;

        if (rust_fn_return(text)) |result| return result;

        const aliased = rust_type_alias(context, text) orelse return null;

        text = aliased;
    }

    return null;
}

fn rust_fn_return(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        if (is_thin_arrow_at(text, index)) {
            if (depth == 0) {
                const rest = scan.trim_ascii(text[index + 2 ..]);
                return if (rest.len > 0) rest else null;
            }

            continue;
        }

        switch (byte) {
            '(', '[', '{', '<' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '>' => {
                if (index == 0) {
                    depth -|= 1;
                } else if (text[index - 1] == '-') {} else {
                    depth -|= 1;
                }
            },
            else => {},
        }
    }

    return null;
}

fn is_thin_arrow_at(text: []const u8, index: usize) bool {
    assert(index < text.len);
    assert(text.len <= std.math.maxInt(u32));

    if (text[index] != '-') return false;
    if (index + 1 >= text.len) return false;
    return text[index + 1] == '>';
}

pub fn binds_a_value(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (token.kind != .identifier) return false;

    switch (context.front.language) {
        .css, .markup, .zig => return false,
        .go, .odin => {
            const class = binding_class(context, token.span()) orelse return false;
            if (class == .type) return false;
            return !number_types.converts(context, token);
        },
        .javascript, .python, .typescript => return binding_class(context, token.span()) != null,
        .rust => {},
    }

    const node = context.function_at(token.offset) orelse return false;
    const function = node.as_function() orelse return false;
    const name = context.text(token);
    var parameters = function.parameters();

    for (0..scylla.limits.parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const position = parameter.name orelse continue;
        if (std.mem.eql(u8, context.front_text(position), name)) return true;
    }

    const extent = Extent.of(node.span()).clipped(.{ .before = token.offset });
    var declarations = context.uses().writes(context, name, extent);

    for (0..declarations.remaining()) |_| {
        const held = context.view(declarations.next() orelse break);
        const declaration = held.as_declaration() orelse continue;
        const declared = declaration.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(declared), name)) return true;
    }

    return false;
}

fn binding_class(context: *const Context, name: Span) ?Bindings.Class {
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index).class else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

pub fn is_string_typed_parameter(context: *const Context, offset: u32, name: []const u8) bool {
    assert(offset <= context.source.len);
    assert(name.len > 0);

    const wanted: []const u8 = switch (context.front.language) {
        .python => "str",
        .typescript => "string",
        else => return false,
    };

    const token: Span = .{ .length = @intCast(name.len), .offset = offset };

    if (binding_class(context, token)) |class| {
        if (class != .parameter) return false;
    }

    const fn_view = context.function_at(offset) orelse return false;
    const function = fn_view.as_function() orelse return false;
    var parameters = function.parameters();

    for (0..scylla.limits.parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;
        if (python_rebinds_as_another(context, fn_view, name, offset)) return false;

        const span = parameter.type_span orelse return false;

        return resolves_to_type_name(context, &.{
            .raw = context.span_text(span),
            .wanted = wanted,
        });
    }

    return false;
}

fn python_rebinds_as_another(
    context: *const Context,
    function: View,
    name: []const u8,
    offset: u32,
) bool {
    assert(function.span().offset <= offset);
    assert(name.len > 0);
    assert(offset <= context.source.len);

    if (context.front.language != .python) return false;

    const extent: Extent = .{ .from = function.span().offset, .until = offset };
    var writes = context.uses().writes(context, name, extent);

    for (0..writes.remaining()) |_| {
        const held = context.view(writes.next_last() orelse break);
        const owner = context.function_at(held.span().offset) orelse continue;
        if (owner.index() != function.index()) continue;

        const assign = held.python.as_assign() orelse continue;
        if (assign.kind() == .aug_assign) continue;

        const value = assign.value() orelse continue;
        if (value.span().contains(offset)) continue;

        var targets = assign.targets();

        for (0..targets.remaining) |_| {
            const target = targets.next() orelse break;
            if (target.kind() != .name_node) continue;
            if (!std.mem.eql(u8, context.span_text(target.span()), name)) continue;
            return !python_keeps_a_string(context, value, name);
        }
    }

    return false;
}

fn python_keeps_a_string(context: *const Context, value: PythonView, name: []const u8) bool {
    assert(value.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = unwrap_tokens(context.tokens_in(value.span()));
    if (tokens.len == 0) return false;
    if (tokens[0].kind == .string) return true;

    const head = context.text(tokens[0]);

    if (std.mem.eql(u8, head, "str")) {
        return tokens.len > 1 and tokens[1].is_punctuation(.paren_open);
    }

    if (!std.mem.eql(u8, head, name)) return false;
    if (tokens.len < 3) return tokens.len == 1;
    if (std.mem.eql(u8, context.text(tokens[1]), "+")) return true;
    if (tokens[1].is_punctuation(.bracket_open)) return true;
    if (!tokens[1].is_punctuation(.dot)) return false;

    return scan.word_in(&python_string_methods, context.text(tokens[2]));
}

fn resolves_to_type_name(
    context: *const Context,
    options: *const struct { raw: []const u8, wanted: []const u8 },
) bool {
    assert(options.raw.len <= context.source.len);
    assert(options.wanted.len > 0);

    var text = options.raw;

    for (0..alias_depth_max + 1) |_| {
        text = unquote_and_unwrap(text);
        if (std.mem.eql(u8, text, options.wanted)) return true;

        const next = switch (context.front.language) {
            .python => python_file_alias(context, text),
            .typescript => assert_return_value_javascript.aliased_type(context, text),
            else => null,
        };

        text = next orelse return false;
    }

    return false;
}

pub fn guard_condition_span(context: *const Context, statement: View) ?Span {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (statement.category() != .branch) return null;

    if (context.front.language == .python) {
        const condition = Domains.guard_condition(context, statement) orelse return null;

        return slice_span(&.{ .slice = condition, .source = context.source });
    }

    if (support.panic_guard_condition_span(context, statement)) |span| return span;

    return unreachable_guard_condition_span(context, statement);
}

fn unreachable_guard_condition_span(context: *const Context, statement: View) ?Span {
    assert(statement.category() == .branch);
    assert(statement.span().end() <= context.source.len);

    switch (context.front.language) {
        .odin, .rust, .zig => {},
        else => return null,
    }

    if (branch_has_else_token(context, statement)) return null;

    const tokens = context.front.tokens();
    const first = statement.token_start();
    if (first >= tokens.len) return null;
    if (!std.mem.eql(u8, context.front_text(first), "if")) return null;

    if (first > 0) {
        if (scylla.stream.significant_previous(tokens, first)) |before| {
            if (tokens[before].is_keyword(.branch_else)) return null;
        }
    }

    const body = branch_body_of(statement) orelse return null;
    if (!body_is_sole_unreachable(context, body)) return null;

    const start = tokens[first].end();
    const finish = body.span().offset;
    if (start >= finish) return null;

    return .{ .length = finish - start, .offset = start };
}

fn branch_has_else_token(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    const tokens = context.front.tokens();
    var positions = branch.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (tokens[position].is_keyword(.branch_else)) return true;
    }

    var children = branch.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const start = child.token_start();
        if (start >= tokens.len) continue;
        if (tokens[start].is_keyword(.branch_else)) return true;
    }

    return false;
}

fn branch_body_of(branch: View) ?View {
    assert(branch.category() == .branch);
    assert(branch.index() < branch.node_count());

    if (branch.as_statement()) |parsed| {
        if (parsed.body()) |body| return body;
    }

    var iterator_first = branch.children();
    var iterator_last = branch.children();
    const first = iterator_first.next() orelse return null;
    const last = iterator_last.last() orelse return null;
    if (last.index() == first.index()) return null;
    return last;
}

fn body_is_sole_unreachable(context: *const Context, body: View) bool {
    assert(body.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const inner = if (body.category() == .block) blk: {
        var children = body.children();
        const sole = children.next() orelse return false;
        if (children.next() != null) return false;
        break :blk sole;
    } else body;

    return tokens_only_unreachable(context, context.tokens_in(inner.span()));
}

fn tokens_only_unreachable(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var called = false;
    var named = false;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.semicolon)) continue;

        if (token.closes_a_group_or_block()) depth -|= 1;

        const opens = token.opens_a_group_or_block();
        defer depth += @intFromBool(opens);

        if (depth > 0) continue;
        if (token.closes_a_group_or_block()) continue;

        const text = context.text(token);

        if (std.mem.eql(u8, text, "unreachable")) {
            named = true;

            continue;
        }

        if (!named) {
            if (!unreachable_path_word(context, token)) return false;

            continue;
        }

        if (called) return false;

        if (opens) {
            called = true;

            continue;
        }

        if (!std.mem.eql(u8, text, "!")) return false;
    }

    return named and (called or context.front.language == .zig);
}

fn unreachable_path_word(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .rust) return false;

    return scan.word_in(&rust_unreachable_path, context.text(token));
}

pub fn odin_expression_mix_kind(context: *const Context, value: []const Token) OdinMixKind {
    assert(context.front.language == .odin);
    assert(value.len <= context.tokens.len);

    return odin_mix_flags(context, value).classify();
}

fn odin_mix_flags(context: *const Context, value: []const Token) OdinMixFlags {
    assert(context.front.language == .odin);
    assert(value.len <= context.tokens.len);

    var flags: OdinMixFlags = .{};
    var paren_depth: u32 = 0;
    var bracket_depth: u32 = 0;

    for (value, 0..) |token, index| {
        if (token.is_punctuation(.bracket_open)) bracket_depth += 1;
        if (token.is_punctuation(.bracket_close)) bracket_depth -|= 1;
        if (bracket_depth > 0) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind == .string) continue;

        if (token.is_punctuation(.paren_open)) {
            if (is_odin_forwarded_call_open(context, value, index)) paren_depth += 1;

            continue;
        }

        if (token.is_punctuation(.paren_close)) {
            paren_depth -|= 1;

            continue;
        }

        if (paren_depth > 0) continue;

        odin_mix_step(context, value, index, &flags);
    }

    const mixes = flags.has_mul or flags.has_shift;

    if (mixes) {
        if (!flags.disallowed) odin_mix_names(context, value, &flags);
    }

    return flags;
}

fn odin_mix_names(context: *const Context, value: []const Token, flags: *OdinMixFlags) void {
    assert(context.front.language == .odin);
    assert(value.len <= context.tokens.len);

    if (flags.has_large_const) return;

    for (value, 0..) |token, index| {
        if (token.kind != .identifier) continue;

        if (index > 0) {
            if (value[index - 1].is_punctuation(.dot)) continue;
        }

        if (index + 1 < value.len) {
            if (value[index + 1].is_punctuation(.paren_open)) continue;
        }

        const text = odin_constant_value(context, context.text(token)) orelse continue;

        if (is_large_hash_constant(text)) {
            flags.has_large_const = true;

            return;
        }
    }
}

fn odin_constant_value(context: *const Context, name: []const u8) ?[]const u8 {
    assert(context.front.language == .odin);
    assert(name.len > 0);

    var file = context.front.view(0) orelse return null;

    assert(file.category() == .file);

    var declarations = file.children_of(.declaration);

    for (0..declarations.remaining) |_| {
        const held = declarations.next() orelse break;
        const declaration = held.as_declaration() orelse continue;
        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const value = declaration.value() orelse return null;
        const tokens = unwrap_tokens(context.tokens_in(value.span()));

        if (tokens.len == 1) return context.text(tokens[0]);
        if (tokens.len != 4) return null;
        if (!number_types.converts(context, tokens[0])) return null;
        if (!tokens[1].is_punctuation(.paren_open)) return null;
        return context.text(tokens[2]);
    }

    return null;
}

pub fn odin_shifts_a_product(context: *const Context, value: []const Token) bool {
    assert(context.front.language == .odin);
    assert(value.len <= context.tokens.len);

    const flags = odin_mix_flags(context, value);
    if (!flags.has_shift) return false;
    if (flags.disallowed) return false;

    const inner = unwrap_tokens(value);
    if (inner.len < 3) return false;
    if (inner[0].kind != .identifier) return false;
    if (!scan.word_in(&odin_shift_operations, context.text(inner[1]))) return false;

    const written = odin_local_value(context, inner[0]) orelse return false;
    const product = odin_mix_flags(context, written);
    if (product.disallowed) return false;
    return product.has_mul and product.has_large_const;
}

fn odin_local_value(context: *const Context, name: Token) ?[]const Token {
    assert(name.kind == .identifier);
    assert(name.end() <= context.source.len);

    const function = context.function_at(name.offset) orelse return null;
    const tokens = context.tokens_in(.{
        .length = name.offset - function.span().offset,
        .offset = function.span().offset,
    });
    var written: ?[]const Token = null;

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), context.text(name))) continue;
        if (index + 1 >= tokens.len) continue;

        if (index > 0) {
            if (tokens[index - 1].is_punctuation(.dot)) continue;
        }

        const operator = tokens[index + 1];
        const text = context.text(operator);

        if (scan.word_in(&odin_binders, text)) {
            written = statement_rest(tokens[index + 2 ..]);

            continue;
        }

        if (text.len < 2) continue;
        if (text[text.len - 1] != '=') continue;
        if (!scan.word_in(&comparison_operators, text)) written = null;
    }

    return written;
}

fn statement_rest(tokens: []const Token) []const Token {
    assert(tokens.len <= std.math.maxInt(u32));

    const end = for (tokens, 0..) |token, position| {
        if (token.kind == .newline) break position;
        if (token.is_punctuation(.semicolon)) break position;
    } else tokens.len;

    assert(end <= tokens.len);

    return tokens[0..end];
}

fn odin_mix_step(
    context: *const Context,
    value: []const Token,
    index: usize,
    flags: *OdinMixFlags,
) void {
    assert(index < value.len);
    assert(context.front.language == .odin);

    const token = value[index];
    const text = context.text(token);

    if (token.kind == .number) {
        if (is_large_hash_constant(text)) flags.has_large_const = true;

        return;
    }

    if (is_odin_rotation_call(context, value, index)) {
        flags.mix = true;

        return;
    }

    if (std.mem.eql(u8, text, "transmute")) {
        flags.disallowed = true;

        return;
    }

    if (std.mem.eql(u8, text, "cast")) {
        flags.wrapping = true;

        return;
    }

    if (std.mem.eql(u8, text, "auto_cast")) {
        flags.wrapping = true;

        return;
    }

    if (token.kind == .identifier) {
        if (number_types.converts(context, token)) {
            if (index + 1 < value.len) {
                if (value[index + 1].is_punctuation(.paren_open)) flags.wrapping = true;
            }

            return;
        }
    }

    if (token.kind != .punctuation) return;

    odin_mix_punctuation(context, value, index, text, flags);
}

fn odin_mix_punctuation(
    context: *const Context,
    value: []const Token,
    index: usize,
    text: []const u8,
    flags: *OdinMixFlags,
) void {
    assert(index < value.len);
    assert(text.len > 0);

    if (std.mem.eql(u8, text, "~")) {
        flags.mix = true;

        return;
    }

    if (std.mem.eql(u8, text, "|")) {
        if (odin_bar_is_rotation(context, value, index)) {
            flags.mix = true;
        } else {
            flags.disallowed = true;
        }

        return;
    }

    if (scan.word_in(&odin_disallowed_operations, text)) {
        flags.disallowed = true;

        return;
    }

    if (scan.word_in(&odin_shift_operations, text)) {
        flags.has_shift = true;
        flags.wrapping = true;

        return;
    }

    if (scan.word_in(&odin_wrapping_operations, text)) {
        if (std.mem.eql(u8, text, "*")) flags.has_mul = true;

        flags.wrapping = true;
    }
}

fn is_odin_forwarded_call_open(context: *const Context, value: []const Token, open: usize) bool {
    assert(open < value.len);
    assert(value[open].is_punctuation(.paren_open));

    if (open == 0) return false;

    const before = value[open - 1];
    if (before.kind != .identifier) return false;

    const text = context.text(before);
    if (std.mem.eql(u8, text, "cast")) return false;
    if (std.mem.eql(u8, text, "transmute")) return false;
    if (number_types.converts(context, before)) return false;
    if (names_a_rotation(text)) return false;
    return true;
}

fn is_odin_rotation_call(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (value[index].kind != .identifier) return false;
    if (!names_a_rotation(context.text(value[index]))) return false;
    if (index + 1 >= value.len) return false;
    return value[index + 1].is_punctuation(.paren_open);
}

fn names_a_rotation(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (odin_rotation_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return true;
    }

    const stem = std.mem.trimEnd(u8, text, "0123456789");

    for (odin_rotation_suffixes) |suffix| {
        const head = std.mem.cutSuffix(u8, stem, suffix) orelse continue;
        if (head.len == 0) return true;
        if (head[head.len - 1] == '_') return true;
    }

    return false;
}

fn odin_bar_is_rotation(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(std.mem.eql(u8, context.text(value[index]), "|"));

    const left_shift = odin_side_shift(context, value[0..index], true);
    const right_shift = odin_side_shift(context, value[index + 1 ..], false);
    if (left_shift == 0) return false;
    if (right_shift == 0) return false;
    return left_shift != right_shift;
}

fn odin_side_shift(context: *const Context, side: []const Token, from_end: bool) u8 {
    assert(side.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const trimmed = unwrap_tokens(side);
    if (trimmed.len == 0) return 0;

    var slice = trimmed;

    if (from_end) {
        if (slice[slice.len - 1].is_punctuation(.paren_close)) {
            if (matching_open_paren(slice, slice.len - 1)) |open| {
                slice = slice[open + 1 .. slice.len - 1];
            }
        }
    } else if (slice[0].is_punctuation(.paren_open)) {
        if (matching_close_paren(slice, 0)) |close| {
            slice = slice[1..close];
        }
    } else {}

    var depth: u32 = 0;

    for (slice) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.kind != .punctuation) continue;

        const text = context.text(token);
        if (std.mem.eql(u8, text, "<<")) return 1;
        if (std.mem.eql(u8, text, ">>")) return 2;
    }

    return 0;
}

fn is_large_hash_constant(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (has_hex_prefix(text)) {
        var digits: u32 = 0;

        for (text[2..]) |byte| {
            if (byte == '_') continue;
            if (!std.ascii.isHex(byte)) return false;

            digits += 1;
        }

        return digits >= 5;
    }

    var value: u64 = 0;

    for (text) |byte| {
        if (byte == '_') continue;
        if (!std.ascii.isDigit(byte)) return false;

        value = value *| 10 +| (byte - '0');
    }

    return value >= hash_constant_min;
}

fn has_hex_prefix(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, text, "0x")) return true;
    return std.mem.startsWith(u8, text, "0X");
}

pub fn odin_compound_mix_kind(
    context: *const Context,
    op_text: []const u8,
    rhs: []const Token,
) OdinMixKind {
    assert(context.front.language == .odin);
    assert(op_text.len > 0);
    assert(rhs.len <= context.tokens.len);

    if (scan.word_in(&odin_disallowed_compound, op_text)) return .disallowed;

    const rhs_kind = if (rhs.len > 0) odin_expression_mix_kind(context, rhs) else .none;
    if (rhs_kind == .disallowed) return .disallowed;
    if (std.mem.eql(u8, op_text, "~=")) return .mix;
    if (rhs_kind == .mix) return .mix;
    if (scan.word_in(&odin_wrapping_compound, op_text)) return .wrapping;
    return .disallowed;
}

pub fn tokens_mention_identifier(
    context: *const Context,
    tokens: []const Token,
    name: []const u8,
) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), name)) return true;
    }

    return false;
}

pub fn slice_span(options: *const struct { slice: []const u8, source: []const u8 }) ?Span {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.slice.len <= options.source.len);

    if (options.slice.len == 0) return null;

    const base = @intFromPtr(options.source.ptr);
    const start = @intFromPtr(options.slice.ptr);
    if (start < base) return null;

    const offset = start - base;
    if (offset > options.source.len) return null;
    if (options.slice.len > options.source.len - offset) return null;

    return .{ .length = @intCast(options.slice.len), .offset = @intCast(offset) };
}

fn unwrap_tokens(tokens: []const Token) []const Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var start: usize = 0;
    var end: usize = tokens.len;

    for (tokens) |token| {
        if (Token.is_significant(token.kind)) break;

        start += 1;
    }

    for (tokens[start..]) |_| {
        if (Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    var current = tokens[start..end];

    for (0..group_depth_max) |_| {
        if (current.len < 2) break;
        if (!current[0].is_punctuation(.paren_open)) break;
        if (!current[current.len - 1].is_punctuation(.paren_close)) break;

        const close = matching_close_paren(current, 0) orelse break;
        if (close + 1 != current.len) break;

        current = current[1 .. current.len - 1];
    }

    return current;
}

fn matching_close_paren(tokens: []const Token, open: usize) ?usize {
    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.paren_open));

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;

        if (token.closes_a_group_or_block()) {
            if (depth == 0) return null;

            depth -= 1;

            if (depth == 0) return position;
        }
    }

    return null;
}

fn matching_open_paren(tokens: []const Token, close: usize) ?usize {
    assert(close < tokens.len);
    assert(tokens[close].is_punctuation(.paren_close));

    var depth: u32 = 0;
    var cursor = close;

    for (0..close + 1) |_| {
        const token = tokens[cursor];

        if (token.closes_a_group_or_block()) depth += 1;
        if (token.opens_a_group_or_block()) depth -|= 1;
        if (depth == 0) return cursor;
        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}

fn unquote_and_unwrap(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);

    for (0..group_depth_max) |_| {
        const before = text.len;

        if (text.len >= 2) {
            if (text[0] == text[text.len - 1]) {
                switch (text[0]) {
                    '"', '\'' => text = scan.trim_ascii(text[1 .. text.len - 1]),
                    else => {},
                }
            }
        }

        text = unwrap_parens_text(text);
        if (text.len == before) break;
    }

    return text;
}

fn unwrap_parens_text(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);

    for (0..group_depth_max) |_| {
        if (text.len < 2) break;
        if (text[0] != '(') break;
        if (text[text.len - 1] != ')') break;
        if (!parens_cover_all(text)) break;

        text = scan.trim_ascii(text[1 .. text.len - 1]);
    }

    return text;
}

fn parens_cover_all(text: []const u8) bool {
    assert(text.len >= 2);
    assert(text[0] == '(');

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return false;

                depth -= 1;

                if (depth == 0) return index + 1 == text.len;
            },
            else => {},
        }
    }

    return false;
}
