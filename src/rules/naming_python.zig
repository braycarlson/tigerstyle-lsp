const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const scan = scylla.scan;
const support = @import("support.zig");
const Context = @import("context.zig");
const Declaration = @import("declarations.zig").Declaration;
const PythonView = scylla.python.View;
const Span = scylla.Span;

pub const Spellings = struct {
    name: []const u8,
    position: u32 = 0,

    pub fn next(spellings: *Spellings) ?[]const u8 {
        const name = spellings.name;

        assert(name.len > 0);
        assert(spellings.position < name.len);

        if (spellings.position == 0) {
            spellings.position = 1;

            return name;
        }

        if (name[0] != '_') return null;

        const start = std.mem.findPos(u8, name, spellings.position + 1, "__") orelse return null;

        spellings.position = @intCast(start);

        return name[start..];
    }
};

const UnionArms = struct {
    has_builtin: bool = false,
    has_imported: bool = false,
    has_other: bool = false,
    has_type: bool = false,

    fn add(union_arms: *UnionArms, context: *const Context, arm: PythonView) void {
        assert(arm.span().end() <= context.source.len);
        assert(arm.index() < context.front.node_count());

        if (union_arm_is_type(context, arm)) {
            union_arms.has_type = true;

            if (arm_rejects_values(context, arm)) union_arms.has_builtin = true;
        } else if (union_arm_is_acronym_class(context, arm)) {
            assert(arm.span().length > 0);
        } else if (union_arm_is_imported(context, arm)) {
            union_arms.has_imported = true;
        } else {
            union_arms.has_other = true;
        }
    }

    fn spell_a_type(union_arms: *const UnionArms) bool {
        if (union_arms.has_builtin) assert(union_arms.has_type);

        if (union_arms.has_other) return false;
        if (union_arms.has_imported) return union_arms.has_builtin;
        return union_arms.has_type;
    }
};

pub const mangled_bytes_max: u32 = naming.rendered_bytes_max + naming.name_bytes_max;
const target_depth_max: u32 = 16;

fn arm_rejects_values(context: *const Context, arm: PythonView) bool {
    assert(arm.span().end() <= context.source.len);
    assert(arm.index() < context.front.node_count());

    const unwrapped = arm.unwrap_parenthesized();
    if (unwrapped.kind() == .constant) return true;
    if (unwrapped.kind() != .name_node) return false;

    const text = unwrapped.text(context.source);
    if (support.is_primitive_type(context, text)) return true;
    return scan.word_in(&naming.python_builtin_class_names, text);
}

fn atom_is_type(context: *const Context, node: PythonView) bool {
    assert(node.span().end() <= context.source.len);
    assert(node.index() < context.front.node_count());

    return switch (node.kind()) {
        .name_node => name_is_type(context, node),
        .attribute => attribute_is_type_atom(context, node),
        .subscript => subscript_is_type(context, node),
        else => false,
    };
}

fn attribute_is_type_atom(context: *const Context, node: PythonView) bool {
    assert(node.kind() == .attribute);
    assert(node.span().end() <= context.source.len);

    if (naming.python_names_a_module_class(context, node.span())) return true;

    const name = naming.python_trailing_name(context, node) orelse return false;
    const bare = naming.trimmed_underscores(name);
    if (bare.len == 0) return false;

    if (bare.len == 1) {
        if (naming.python_imported_origin_in(context, node.span(), &.{"re"}) != null) return false;
    }

    return type_identifier(bare);
}

fn attribute_reads_a_value(context: *const Context, index: PythonView) bool {
    assert(index.kind() == .attribute);
    assert(index.span().end() <= context.source.len);

    const name = naming.python_trailing_name(context, index) orelse return true;
    if (name_is_constant(name)) return true;
    return !naming.python_attribute_root_is_import_or_type(context, index);
}

fn constant_spells_a_type(context: *const Context, index: PythonView) bool {
    assert(index.kind() == .constant);
    assert(index.span().end() <= context.source.len);

    const text = index.text(context.source);
    if (std.mem.eql(u8, text, "None")) return true;
    if (std.mem.eql(u8, text, "...")) return true;

    const spelled = context.span_text(naming.python_strip_outer_quotes_span(
        context.source,
        index.span(),
    ));

    if (spelled.len == text.len) return false;

    const end = std.mem.findAny(u8, spelled, "[ |") orelse spelled.len;
    const head = naming.segment_last(spelled[0..end]);
    if (head.len == 0) return false;
    if (support.is_primitive_type(context, head)) return true;
    return type_identifier(naming.trimmed_underscores(head));
}

pub fn comprehension_captures(
    context: *const Context,
    name: Span,
    scopes: struct { outer: u32, reader: u32 },
) bool {
    const bindings = context.front.bindings();
    const semantic = bindings.python;

    assert(name.length > 0);
    assert(scopes.outer <= scopes.reader);
    assert(scopes.reader < semantic.scope_count());

    const outer = scopes.outer;
    if (outer == scopes.reader) return false;

    const inlined_host = semantic.scope_at(outer).extension.inlined_host;
    const host = if (inlined_host < semantic.scope_count()) inlined_host else outer;
    const mangled = context.mangled_text(name);

    var variables = context.names().comprehension_variables_in(&.{
        .name = mangled,
        .scope = outer,
    });

    for (0..variables.count_max()) |_| {
        const binding = semantic.at(variables.next() orelse return false);
        const scope = binding.scope;
        if (semantic.scope_at(scope).extension.inlined_host != host) continue;
        if (!naming.is_named(context, binding.name, mangled)) continue;
        if (naming.scope_is_ancestor(bindings, .{
            .ancestor = scopes.reader,
            .descendant = scope,
        })) continue;
        if (naming.scope_is_ancestor(bindings, .{
            .ancestor = outer,
            .descendant = scope,
        })) return true;
    }

    return false;
}

pub fn comprehension_shadows(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    if (context.front.language != .python) return false;

    const held = bindings.at(binding);

    return context.names().may_be_shadowed(&.{
        .name = context.mangled_text(held.name),
        .scope = held.scope,
    });
}

pub fn import_rebound(context: *const Context, index: u32) ?Declaration {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(index < bindings.count());

    const held = bindings.at(index);
    var first: ?Span = null;
    var node: u32 = 0;
    var references = bindings.references_of(index);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (!reference.is_store) continue;
        if (naming.python_deletes(context, reference.node)) continue;
        if (context.view(reference.node).declaring_of().category() == .assignment) continue;

        if (first) |earlier| {
            if (earlier.offset <= reference.name.offset) continue;
        }

        first = reference.name;
        node = reference.node;
    }

    const written = first orelse return null;
    const name = context.span_text(held.name);
    const mangled = context.mangled_text(held.name);
    if (!std.mem.eql(u8, context.span_text(written), name)) return null;

    var pending = bindings.binding_newest(held.scope, &.{
        .name = mangled,
        .source = context.source,
    });

    for (0..bindings.count()) |_| {
        const other_index = pending orelse break;
        const other = bindings.at(other_index);

        pending = bindings.binding_older(other_index, &.{
            .name = mangled,
            .source = context.source,
        });

        if (other.class == .other) continue;
        if (other.class == .import) continue;
        if (std.mem.eql(u8, context.span_text(other.name), name)) return null;
    }

    const token = context.lexer_index_at(written.offset) orelse return null;

    return .{
        .field = false,
        .kind = .value,
        .node = context.view(node).declaring_of(),
        .parameter = false,
        .token = token,
    };
}

pub fn mangled_rename(
    context: *const Context,
    buffer: *[mangled_bytes_max]u8,
    options: *const struct { name: Span, rendered: []const u8 },
) ?[]const u8 {
    assert(options.name.length > 0);
    assert(options.rendered.len > 0);

    const spelled = context.span_text(options.name);
    const mangled = context.mangled_text(options.name);
    if (std.mem.eql(u8, mangled, spelled)) return options.rendered;
    if (!std.mem.endsWith(u8, mangled, spelled)) return null;

    const class = mangled[0 .. mangled.len - spelled.len];

    return std.mem.print(buffer, "{s}{s}", .{ class, options.rendered }) catch |err| switch (err) {
        error.NoSpaceLeft => null,
    };
}

fn name_is_constant(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (name.len == 1) return false;
    return naming.is_screaming(name);
}

fn name_is_type(context: *const Context, node: PythonView) bool {
    assert(node.kind() == .name_node);
    assert(node.span().end() <= context.source.len);
    assert(context.front.language == .python);

    const text = node.text(context.source);
    if (text.len == 0) return false;
    if (support.is_literal_constant(text)) return false;
    if (support.is_primitive_type(context, text)) return true;
    if (scan.word_in(&naming.python_builtin_class_names, text)) return true;
    if (naming.class_named(context, text) != null) return true;

    if (naming.python_names_a_module_class(context, node.span())) return true;

    const modules = &naming.python_type_modules;

    if (naming.python_imported_origin_in(context, node.span(), modules)) |origin| {
        const bare_origin = naming.trimmed_underscores(origin);

        if (bare_origin.len > 0) {
            if (type_identifier(bare_origin)) return true;
        }
    }

    if (naming.python_binding_at(context, node.span())) |bound| {
        return switch (bound.class) {
            .type => true,
            .import => naming.python_imported_is_class(context, bound, node.span()),
            .constant, .local => naming.python_binding_holds_a_type(context, bound),
            else => false,
        };
    }

    const bare = naming.trimmed_underscores(text);
    if (bare.len == 0) return false;
    return type_identifier(bare);
}

fn name_reads_a_value(context: *const Context, index: PythonView) bool {
    assert(index.kind() == .name_node);
    assert(index.span().end() <= context.source.len);

    if (name_is_type(context, index)) return false;

    if (name_is_constant(index.text(context.source))) return true;

    const bound = naming.python_binding_at(context, index.span()) orelse return false;

    return bound.class != .import;
}

fn names_a_private(context: *const Context, name: Span) bool {
    assert(name.length > 0);
    assert(context.front.language == .python);

    return scylla.python.identifier.is_private(context.span_text(name));
}

fn push_tuple_children(
    tuple: PythonView,
    stack: *[target_depth_max]PythonView,
    count: *u32,
) bool {
    assert(tuple.kind() == .tuple);
    assert(count.* <= target_depth_max);

    var items = tuple.children();
    if (items.remaining == 0) return false;

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        if (count.* >= target_depth_max) return false;

        stack[count.*] = item;
        count.* += 1;
    }

    return true;
}

pub fn spelled_by_class(
    context: *const Context,
    options: *const struct { binding: u32, sibling: u32 },
) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(options.sibling < bindings.count());

    const is_private = names_a_private(context, bindings.at(options.binding).name);
    if (names_a_private(context, bindings.at(options.sibling).name) != is_private) return true;

    var references = bindings.references_of(options.sibling);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;
        if (names_a_private(context, reference.name) != is_private) return true;
    }

    return false;
}

fn subscript_arguments_are_types(context: *const Context, subscript: PythonView) bool {
    assert(subscript.kind() == .subscript);
    assert(subscript.span().end() <= context.source.len);

    const base = subscript.child_first() orelse return false;
    const slice = base.sibling_next() orelse return false;
    var stack: [target_depth_max]PythonView = undefined;
    var count: u32 = 1;
    var seen_argument = false;

    stack[0] = slice;

    for (0..target_depth_max * 2) |_| {
        if (count == 0) return seen_argument;

        count -= 1;

        const current = stack[count].unwrap_parenthesized();

        switch (current.kind()) {
            .tuple => if (!push_tuple_children(current, &stack, &count)) return false,
            .bin_op => {
                if (current.token_first(.bar) == null) return false;

                const left = current.child_first() orelse return false;
                const right = left.sibling_next() orelse return false;
                if (count + 2 > target_depth_max) return false;

                stack[count] = left;
                stack[count + 1] = right;
                count += 2;
            },
            .subscript => {
                const head = current.child_first() orelse return false;
                if (count >= target_depth_max) return false;

                stack[count] = head;
                count += 1;
            },
            .constant => {
                const text = current.text(context.source);

                if (std.mem.eql(u8, text, "None")) {
                    seen_argument = true;
                } else if (std.mem.eql(u8, text, "...")) {
                    seen_argument = true;
                } else {
                    return false;
                }
            },
            .name_node => {
                if (!name_is_type(context, current)) return false;

                seen_argument = true;
            },
            .attribute => {
                if (!attribute_is_type_atom(context, current)) return false;

                seen_argument = true;
            },
            else => return false,
        }
    }

    return false;
}

pub fn subscript_is_type(context: *const Context, node: PythonView) bool {
    assert(node.kind() == .subscript);
    assert(node.span().end() <= context.source.len);

    const base = node.child_first() orelse return false;
    if (subscript_reads_a_value(context, base)) return false;

    if (base.kind() == .name_node) {
        if (name_is_type(context, base)) return true;

        const bound = naming.python_binding_at(context, base.span()) orelse return false;
        if (bound.class != .import) return false;
        return subscript_arguments_are_types(context, node);
    }

    if (base.kind() == .attribute) {
        if (naming.python_names_a_module_class(context, base.span())) return true;

        const name = naming.python_trailing_name(context, base) orelse return false;
        const bare = naming.trimmed_underscores(name);

        if (bare.len > 0) {
            if (type_identifier(bare)) return true;
        }

        if (naming.python_attribute_root_is_import_or_type(context, base)) {
            return subscript_arguments_are_types(context, node);
        }
    }

    return false;
}

fn subscript_reads_a_value(context: *const Context, base: PythonView) bool {
    assert(base.span().end() <= context.source.len);
    assert(context.front.language == .python);

    const index = (base.sibling_next() orelse return false).unwrap_parenthesized();
    const modules = &naming.python_typing_modules;

    if (naming.python_imported_origin_in(context, base.span(), modules) != null) {
        return index.kind() == .slice;
    }

    if (base.kind() == .name_node) {
        const text = base.text(context.source);
        if (support.is_primitive_type(context, text)) return index.kind() == .slice;

        if (naming.class_named(context, text)) |class| {
            if (naming.derives_from(context, class, &naming.python_enum_constructors)) return true;
        }
    }

    return switch (index.kind()) {
        .bin_op => index.token_first(.bar) == null,
        .call, .slice, .unary_op => true,
        .constant => !constant_spells_a_type(context, index),
        .attribute => attribute_reads_a_value(context, index),
        .name_node => name_reads_a_value(context, index),
        .tuple => tuple_holds_a_slice(index),
        else => false,
    };
}

pub fn subscript_takes_a_variable(context: *const Context, value: PythonView) bool {
    assert(value.span().end() <= context.source.len);
    assert(context.front.language == .python);

    const held = value.unwrap_parenthesized();
    if (held.kind() != .subscript) return false;

    const base = held.child_first() orelse return false;
    const index = (base.sibling_next() orelse return false).unwrap_parenthesized();
    if (base.kind() != .name_node) return false;
    if (index.kind() != .name_node) return false;

    if (name_is_constant(index.text(context.source))) return false;

    if (naming.class_named(context, base.text(context.source))) |class| {
        if (naming.derives_from(context, class, &naming.python_enum_constructors)) return false;
    }

    return name_is_type(context, base);
}

fn tuple_holds_a_slice(index: PythonView) bool {
    assert(index.kind() == .tuple);
    assert(index.index() < index.node_count());

    var items = index.children();

    for (0..items.remaining) |_| {
        const item = items.next() orelse return false;
        if (item.kind() == .slice) return true;
    }

    return false;
}

pub fn type_identifier(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (!naming.is_title_case(text)) return false;

    assert(text.len > 0);

    if (text.len > 1) {
        if (naming.is_screaming(text)) return false;
    }

    return true;
}

fn union_arm_is_acronym_class(context: *const Context, arm: PythonView) bool {
    assert(arm.span().end() <= context.source.len);
    assert(arm.index() < context.front.node_count());

    const unwrapped = arm.unwrap_parenthesized();

    if (unwrapped.kind() == .name_node) {
        const text = unwrapped.text(context.source);
        if (!naming.is_title_case(text)) return false;
        if (naming.python_binding_at(context, unwrapped.span())) |bound| {
            return bound.class == .import or bound.class == .type;
        }

        return false;
    }

    if (unwrapped.kind() == .attribute) {
        const tail = naming.python_trailing_name(context, unwrapped) orelse return false;
        if (!naming.is_title_case(tail)) return false;
        return naming.python_attribute_root_is_import_or_type(context, unwrapped);
    }

    return false;
}

fn union_arm_is_imported(context: *const Context, arm: PythonView) bool {
    assert(arm.span().end() <= context.source.len);
    assert(arm.index() < context.front.node_count());

    const unwrapped = arm.unwrap_parenthesized();

    if (unwrapped.kind() == .name_node) {
        const bound = naming.python_binding_at(context, unwrapped.span()) orelse return false;
        return bound.class == .import;
    }

    if (unwrapped.kind() != .attribute) return false;
    return naming.python_attribute_root_is_import_or_type(context, unwrapped);
}

fn union_arm_is_type(context: *const Context, arm: PythonView) bool {
    assert(arm.span().end() <= context.source.len);
    assert(arm.index() < context.front.node_count());

    const unwrapped = arm.unwrap_parenthesized();

    if (unwrapped.kind() == .constant) {
        const text = unwrapped.text(context.source);
        return std.mem.eql(u8, text, "None");
    }

    return atom_is_type(context, unwrapped);
}

pub fn union_is_type(context: *const Context, initial: PythonView) bool {
    assert(initial.kind() == .bin_op);
    assert(initial.span().end() <= context.source.len);

    var current = initial;
    var union_arms: UnionArms = .{};

    for (0..target_depth_max) |_| {
        if (current.token_first(.bar) == null) return false;

        const left = current.child_first() orelse return false;
        const right = left.sibling_next() orelse return false;

        union_arms.add(context, right);

        if (left.kind() != .bin_op) {
            union_arms.add(context, left);

            return union_arms.spell_a_type();
        }

        current = left;
    }

    return false;
}
