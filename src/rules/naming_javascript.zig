const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const scan = scylla.scan;
const support = @import("support.zig");
const Context = @import("context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("declarations.zig");
const FrontBindings = scylla.Front.Bindings;
const JavascriptBindingKind = @FieldType(JavascriptSemantic.Binding, "kind");
const JavascriptKind = scylla.javascript.Kind;
const JavascriptSemantic = @typeInfo(@FieldType(FrontBindings, "javascript")).pointer.child;
const JavascriptView = scylla.javascript.View;
const SourceType = scylla.SourceType;
const SourceWrites = naming.SourceWrites;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const Views = Context.Views;

pub const Extras = struct {
    binding_index: u32,
    enabled: bool,

    pub fn init(context: *const Context) Extras {
        const enabled = is_script(context);

        assert(!enabled or context.front.language == .javascript or
            context.front.language == .typescript);

        return .{ .binding_index = 0, .enabled = enabled };
    }

    pub fn next(extras: *Extras, context: *const Context) ?Declaration {
        if (!extras.enabled) return null;

        assert(is_script(context));

        return extras.namespace_next(context);
    }

    fn namespace_next(extras: *Extras, context: *const Context) ?Declaration {
        const semantic = semantic_of(context) orelse return null;
        const total = semantic.count();

        assert(extras.binding_index <= total);

        for (extras.binding_index..total) |position| {
            const index: u32 = @intCast(position);

            extras.binding_index = index + 1;

            const binding = semantic.at(index);
            if (binding.kind != .namespace) continue;
            if (binding.node >= context.front.node_count()) continue;
            if (earlier_binding_in_scope(context, semantic, index, &.{.namespace})) continue;

            const token = context.lexer_index_at(binding.name.offset) orelse continue;
            if (context.tokens[token].kind != .identifier) continue;

            return .{
                .field = false,
                .kind = .value,
                .node = context.view(binding.node).declaring_of(),
                .parameter = false,
                .token = token,
            };
        }

        assert(extras.binding_index == total);

        return null;
    }
};

const AccessorKind = enum {
    getter,
    none,
    setter,
};

const ancestor_depth_max: u32 = 64;
const member_chain_depth_max: u32 = 32;
const scope_depth_max: u32 = 64;

const custom_element_hooks = [_][]const u8{
    "adoptedCallback",
    "attributeChangedCallback",
    "connectedCallback",
    "disconnectedCallback",
};

const protocol_hooks = [_][]const u8{
    "handleEvent",
    "toJSON",
    "toLocaleString",
    "toString",
    "valueOf",
};

const strict_directive = "use strict";

const strict_expansions = [_][]const u8{
    "arguments",
    "interface",
    "package",
    "private",
};

const word_function = "function";

pub fn is_script(context: *const Context) bool {
    const language = context.front.language;

    assert(@backingInt(language) < scylla.Language.count);

    return language == .javascript or language == .typescript;
}

fn semantic_of(context: *const Context) ?*const JavascriptSemantic {
    assert(context.source.len <= std.math.maxInt(u32));

    return switch (context.front.bindings()) {
        .javascript => |held| held,
        else => null,
    };
}

pub fn name_of(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len > 1) {
        if (text[0] == '#') {
            assert(text[1..].len + 1 == text.len);

            return text[1..];
        }
    }

    return text;
}

pub fn adjust_declaration(
    declarations: *const Declarations,
    declaration: Declaration,
) ?Declaration {
    const context = declarations.context;

    assert(is_script(context));
    assert(declaration.token < context.tokens.len);

    if (declaration.field) return adjust_field(context, declaration);
    return adjust_binding(declarations, declaration);
}

fn adjust_field(context: *const Context, declaration: Declaration) ?Declaration {
    assert(declaration.field);
    assert(declaration.token < context.tokens.len);

    const field = declaration.node.as_field() orelse return declaration;
    if (declaration.node.javascript.kind() == .enum_assignment) return null;

    if (declaration.node.javascript.parent()) |parent| {
        if (parent.kind() == .enum_body) return null;
    }

    const expected = field.name_token() orelse return null;
    if (context.tokens[declaration.token].offset != context.front_token(expected).offset) {
        return null;
    }

    if (context.tokens[declaration.token].kind == .string) return null;

    return declaration;
}

fn adjust_binding(declarations: *const Declarations, declaration: Declaration) ?Declaration {
    const context = declarations.context;

    assert(!declaration.field);
    assert(declaration.token < context.tokens.len);

    const semantic = semantic_of(context) orelse return declaration;
    const offset = context.tokens[declaration.token].offset;

    const index = binding_yielded_at(declarations, semantic, offset) orelse
        binding_index_at(context, semantic, offset) orelse return declaration;

    const binding = semantic.at(index);

    switch (binding.kind) {
        .enum_member => {
            if (context.tokens[declaration.token].kind != .identifier) return null;

            var adjusted = declaration;

            adjusted.field = true;
            adjusted.kind = .value;

            return adjusted;
        },
        .@"const" => {
            if (declaration.kind != .type) return declaration;

            var adjusted = declaration;

            adjusted.kind = .value;

            return adjusted;
        },
        .function, .signature => {
            const kinds = [_]JavascriptBindingKind{ .function, .signature };
            if (earlier_binding_in_scope(context, semantic, index, &kinds)) return null;
            return declaration;
        },
        else => return declaration,
    }
}

fn binding_yielded_at(
    declarations: *const Declarations,
    semantic: *const JavascriptSemantic,
    offset: u32,
) ?u32 {
    assert(declarations.binding_index <= semantic.count());
    assert(offset <= declarations.context.source.len);

    if (declarations.binding_index == 0) return null;

    const index = declarations.binding_index - 1;

    assert(index < semantic.count());

    if (semantic.at(index).name.offset != offset) return null;
    return index;
}

fn binding_index_at(
    context: *const Context,
    semantic: *const JavascriptSemantic,
    offset: u32,
) ?u32 {
    const total = semantic.count();

    assert(offset <= context.source.len);
    assert(total <= std.math.maxInt(u32));

    var candidates = context.names().bindings_at(offset);

    for (0..total) |_| {
        const index = candidates.next() orelse return null;
        if (semantic.at(index).name.offset == offset) return index;
    }

    return null;
}

fn earlier_binding_in_scope(
    context: *const Context,
    semantic: *const JavascriptSemantic,
    index: u32,
    kinds: []const JavascriptBindingKind,
) bool {
    assert(index < semantic.count());
    assert(kinds.len > 0);

    const held = semantic.at(index);
    const name = context.span_text(held.name);
    var previous = held.name_previous;

    for (0..index) |_| {
        if (previous >= index) return false;

        const candidate = semantic.at(previous);

        assert(candidate.scope == held.scope);

        previous = candidate.name_previous;

        if (!binding_kind_in(candidate.kind, kinds)) continue;
        if (candidate.name.offset == held.name.offset) continue;
        if (candidate.name.length != held.name.length) continue;
        if (std.mem.eql(u8, context.span_text(candidate.name), name)) return true;
    }

    return false;
}

fn binding_kind_in(
    kind: JavascriptBindingKind,
    kinds: []const JavascriptBindingKind,
) bool {
    assert(kinds.len > 0);

    for (kinds) |wanted| {
        if (kind == wanted) return true;
    }

    return false;
}

pub fn is_member_function(context: *const Context, node: View) bool {
    assert(is_script(context));
    assert(node.category() == .function);

    const enclosing = node.javascript.parent() orelse return false;

    assert(enclosing.index() < node.index());

    switch (enclosing.kind()) {
        .object => return true,
        .class_body => return !is_later_method_overload(context, &.{
            .body = enclosing,
            .method = node.javascript,
        }),
        else => return false,
    }
}

fn is_later_method_overload(
    context: *const Context,
    options: *const struct { body: JavascriptView, method: JavascriptView },
) bool {
    assert(options.body.kind() == .class_body);
    assert(options.method.index() > options.body.index());

    const method_name = member_function_name(context, options.method) orelse return false;
    const method_offset = member_function_offset(context, options.method) orelse return false;
    const method_static = member_is_static(context, options.method, method_offset);
    const method_accessor = accessor_kind(context, options.method, method_offset);
    if (method_accessor != .none) return false;

    var siblings = context.nodes().nodes_of(&.{
        .category = .function,
        .name = method_name,
        .place = .{ .parent = options.body.index() },
    });

    for (0..options.body.node_count()) |_| {
        const sibling = (siblings.next() orelse break).javascript;
        if (sibling.index() >= options.method.index()) break;

        const sibling_offset = member_function_offset(context, sibling) orelse continue;
        if (member_is_static(context, sibling, sibling_offset) != method_static) continue;
        if (accessor_kind(context, sibling, sibling_offset) != .none) continue;

        const sibling_name = member_function_name(context, sibling) orelse continue;
        if (std.mem.eql(u8, sibling_name, method_name)) return true;
    }

    return false;
}

fn member_function_name(context: *const Context, node: JavascriptView) ?[]const u8 {
    assert(node.span().end() <= context.source.len);
    assert(node.kind().category() == .function);

    const wrapped: View = .{ .javascript = node };
    const function = wrapped.as_function() orelse return null;
    const named = function.name_token() orelse return null;

    return context.front_text(named);
}

fn member_function_offset(context: *const Context, node: JavascriptView) ?u32 {
    assert(node.span().end() <= context.source.len);
    assert(node.kind().category() == .function);

    const wrapped: View = .{ .javascript = node };
    const function = wrapped.as_function() orelse return null;
    const named = function.name_token() orelse return null;

    return context.front_token(named).offset;
}

pub fn member_is_static(context: *const Context, node: JavascriptView, name_offset: u32) bool {
    assert(node.span().end() <= context.source.len);
    assert(name_offset <= context.source.len);

    const static_token = node.token_first(.static_keyword) orelse return false;
    return context.front_token(static_token).offset < name_offset;
}

fn accessor_kind(context: *const Context, node: JavascriptView, name_offset: u32) AccessorKind {
    assert(node.span().end() <= context.source.len);
    assert(name_offset <= context.source.len);

    if (node.kind() != .method_definition) return .none;

    const name_token = context.lexer_index_at(name_offset) orelse return .none;
    const before = context.significant_before(name_token) orelse return .none;
    const token = context.tokens[before];
    if (token.offset < node.span().offset) return .none;
    if (token.kind != .identifier) return .none;

    const text = context.text(token);
    if (std.mem.eql(u8, text, "get")) return .getter;
    if (std.mem.eql(u8, text, "set")) return .setter;
    return .none;
}

pub fn literal_key_of(context: *const Context, node: View) ?u32 {
    assert(is_script(context));
    assert(node.span().end() <= context.source.len);

    if (node.javascript.kind() != .pair) return null;

    const parent = node.javascript.parent() orelse return null;
    if (parent.kind() != .object) return null;

    if (parent.parent()) |owner| {
        if (owner.kind() == .import_attribute) return null;
    }

    const named = node.name_token() orelse return null;
    const offset = context.front_token(named).offset;
    if (offset != node.span().offset) return null;

    const token = context.lexer_index_at(offset) orelse return null;
    const tokens = context.tokens;
    if (tokens[token].kind != .identifier) return null;

    const colon = context.significant_after(token) orelse return null;
    if (!tokens[colon].is_punctuation(.colon)) return null;

    assert(colon > token);
    assert(tokens[token].offset == offset);

    return token;
}

pub fn signature_of(node: View) ?View {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    if (node.javascript.kind() == .index_signature) return node;

    var current = node.javascript;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return null;

        assert(parent.index() < current.index());

        switch (parent.kind()) {
            .formal_parameters => {
                const owner = parent.parent() orelse return null;

                return switch (owner.kind()) {
                    .abstract_method_signature,
                    .call_signature,
                    .construct_signature,
                    .constructor_type,
                    .function_signature,
                    .function_type,
                    .method_signature,
                    => .{ .javascript = owner },
                    else => null,
                };
            },
            .array_pattern,
            .assignment_pattern,
            .object_assignment_pattern,
            .object_pattern,
            .optional_parameter,
            .pair_pattern,
            .required_parameter,
            .rest_pattern,
            => current = parent,
            else => return null,
        }
    }

    return null;
}

pub fn parameter_bound(context: *const Context, offset: u32) bool {
    assert(is_script(context));
    assert(offset <= context.source.len);

    const semantic = semantic_of(context) orelse return false;
    return binding_index_at(context, semantic, offset) != null;
}

pub fn parameter_type_span(context: *const Context, node: View, offset: u32) ?Span {
    assert(node == .javascript);
    assert(offset < context.source.len);

    const held = node.javascript;

    if (held.kind() == .index_signature) {
        const named = held.child_first_of(.identifier_node) orelse return null;
        if (named.span().offset != offset) return null;

        const typed = named.sibling_next() orelse return null;
        const span = typed.span();

        assert(span.end() <= context.source.len);

        return span;
    }

    if (node.category() != .parameter) return null;

    const named = parameter_name_node(held) orelse return null;
    if (named.span().offset != offset) return null;

    const annotation = held.child_first_of(.type_annotation) orelse return null;
    const annotated = annotation.child_first() orelse return null;
    const span = annotated.span();

    assert(span.end() <= context.source.len);

    return span;
}

fn parameter_name_node(node: JavascriptView) ?JavascriptView {
    assert(node.kind().category() == .parameter);

    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        assert(child.index() > node.index());

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier, .type_annotation => {},
            .identifier_node => return child,
            .assignment_pattern, .rest_pattern => {
                const inner = child.child_first() orelse return null;
                if (inner.kind() != .identifier_node) return null;
                return inner;
            },
            else => return null,
        }
    }

    return null;
}

pub fn stub_dictates(context: *const Context, declaration: *const Declaration) bool {
    assert(context.front.language == .typescript);
    assert(declaration.token < context.tokens.len);

    if (declaration.parameter) return false;

    const source_type: SourceType = .{
        .flavor = context.front.flavor,
        .language = context.front.language,
    };

    if (source_type.is_stub()) return true;
    return inside_ambient_declaration(declaration.node.javascript);
}

fn inside_ambient_declaration(node: JavascriptView) bool {
    assert(node.index() < node.node_count());

    var current: ?JavascriptView = node;

    for (0..ancestor_depth_max) |_| {
        const held = current orelse return false;
        if (held.kind() == .ambient_declaration) return true;

        current = held.parent();
    }

    return false;
}

pub fn framework_dictates(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(is_script(context));
    assert(declaration.token < context.tokens.len);
    assert(name.len > 0);

    if (declaration.parameter) return false;
    if (is_private_token(context, declaration.token)) return false;

    const node = declaration.node.javascript;
    const parent = node.parent() orelse return false;

    assert(parent.index() < node.index());

    switch (parent.kind()) {
        .object => return scan.word_in(&protocol_hooks, name),
        .class_body => {
            if (scan.word_in(&protocol_hooks, name)) return true;

            const class = parent.parent() orelse return false;
            if (!class_has_base(class)) return false;
            if (scan.word_in(&custom_element_hooks, name)) return true;
            if (!std.mem.eql(u8, name, "observedAttributes")) return false;
            return member_is_static(context, node, context.tokens[declaration.token].offset);
        },
        else => return false,
    }
}

fn class_has_base(class: JavascriptView) bool {
    assert(class.index() < class.node_count());

    const wrapped: View = .{ .javascript = class };
    const container = wrapped.as_container() orelse return false;
    var bases = container.bases();

    return bases.next() != null;
}

pub fn is_private_token(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    const raw = context.text(context.tokens[token]);
    return raw.len > 1 and raw[0] == '#';
}

pub fn is_reserved_expansion(
    context: *const Context,
    declaration: *const Declaration,
    expansion: []const u8,
) bool {
    assert(is_script(context));
    assert(declaration.token < context.tokens.len);
    assert(expansion.len > 0);

    if (!declares_a_binding(context, declaration)) return false;
    if (std.mem.eql(u8, expansion, word_function)) return true;
    if (!scan.word_in(&strict_expansions, expansion)) return false;
    return in_strict_code(context, declaration.node.javascript);
}

fn declares_a_binding(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(is_script(context));

    if (is_private_token(context, declaration.token)) return false;
    if (declaration.parameter) return true;

    switch (declaration.node.javascript.kind()) {
        .optional_parameter, .required_parameter => return true,
        else => {},
    }

    if (declaration.field) return false;
    if (declaration.kind != .function) return true;

    const enclosing = declaration.node.javascript.parent() orelse return true;

    return switch (enclosing.kind()) {
        .class_body, .object => false,
        else => true,
    };
}

fn in_strict_code(context: *const Context, node: JavascriptView) bool {
    assert(is_script(context));
    assert(node.span().end() <= context.source.len);

    if (context.front.language == .typescript) return !inside_ambient_declaration(node);

    const semantic = semantic_of(context) orelse return false;
    if (semantic.scope_at(0).kind == .module) return true;

    var current: ?JavascriptView = node;

    for (0..context.front.node_count()) |_| {
        const held = current orelse return false;

        switch (held.kind()) {
            .class, .class_body, .class_declaration => return true,
            .program => return opens_strict(context, held),
            .statement_block => if (opens_strict(context, held)) return true,
            else => {
                var children = held.children();

                for (0..children.remaining) |_| {
                    const child = children.next() orelse break;
                    if (child.kind() != .statement_block) continue;
                    if (held.kind().category() != .function) break;
                    if (opens_strict(context, child)) return true;
                }
            },
        }

        current = held.parent();
    }

    return false;
}

fn opens_strict(context: *const Context, container: JavascriptView) bool {
    assert(container.span().end() <= context.source.len);
    assert(strict_directive.len > 0);

    var children = container.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return false;
        if (child.kind() == .comment) continue;
        if (child.kind() != .expression_statement) return false;

        const text = scan.trim_ascii(child.text(context.source));
        if (text.len == 0) return false;

        const quotes = text[0] == '"' or text[0] == '\'';
        if (!quotes) return false;

        const quoted = std.mem.trimEnd(u8, text, "; ");
        if (quoted.len != strict_directive.len + 2) continue;
        if (std.mem.eql(u8, quoted[1 .. quoted.len - 1], strict_directive)) return true;
    }

    return false;
}

pub fn aliases_a_foreign_name(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(is_script(context));
    assert(declaration.token < context.tokens.len);
    assert(name.len > 0);

    if (declaration.parameter) return false;

    const bare = std.mem.trim(u8, name, "_");
    if (bare.len == 0) return false;

    const value = alias_value_of(context, declaration) orelse return false;
    const tail = pure_member_chain_tail(context, value) orelse return false;

    if (std.mem.eql(u8, tail, name)) return true;
    return std.mem.eql(u8, tail, bare);
}

fn alias_value_of(context: *const Context, declaration: *const Declaration) ?JavascriptView {
    assert(declaration.token < context.tokens.len);

    const node = declaration.node.javascript;

    return switch (node.kind()) {
        .variable_declarator => declarator: {
            const held = node.as_declarator() orelse break :declarator null;
            const target = held.target() orelse break :declarator null;
            if (target.kind() != .identifier_node) break :declarator null;
            if (target.span().offset != context.tokens[declaration.token].offset) {
                break :declarator null;
            }

            break :declarator held.value();
        },
        .enum_assignment, .field_definition, .public_field_definition => field: {
            const held = declaration.node.as_field() orelse break :field null;
            const value = held.value() orelse break :field null;
            break :field value.javascript;
        },
        .pair => pair: {
            const key = node.child_first() orelse break :pair null;
            break :pair key.sibling_next();
        },
        else => null,
    };
}

fn pure_member_chain_tail(context: *const Context, value: JavascriptView) ?[]const u8 {
    assert(value.span().end() <= context.source.len);

    if (value.kind() != .member_expression) return null;

    const outer = value.as_member() orelse return null;
    const property = outer.property() orelse return null;
    const tail = member_property_name(context, property) orelse return null;
    var current = outer.object() orelse return null;

    for (0..member_chain_depth_max) |_| {
        switch (current.kind()) {
            .identifier_node, .super, .this => return tail,
            .member_expression => {
                const inner = current.as_member() orelse return null;
                const segment = inner.property() orelse return null;
                if (member_property_name(context, segment) == null) return null;

                current = inner.object() orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn member_property_name(context: *const Context, property: JavascriptView) ?[]const u8 {
    assert(property.span().end() <= context.source.len);

    return switch (property.kind()) {
        .private_property_identifier => name_of(property.text(context.source)),
        .property_identifier => property.text(context.source),
        else => null,
    };
}

pub fn is_renamable_binding(context: *const Context, index: u32) bool {
    assert(is_script(context));

    const semantic = semantic_of(context) orelse return false;

    assert(index < semantic.count());

    const binding = semantic.at(index);
    if (binding.scope == 0) return false;

    const scope = semantic.scope_at(binding.scope);

    switch (scope.kind) {
        .ambient, .global, .module => return false,
        .function_name => return true,
        .class => {
            if (scope.node >= context.front.node_count()) return false;
            return context.view(scope.node).javascript.kind() == .class;
        },
        .block, .@"catch", .function, .with => {},
    }

    if (scope.node < context.front.node_count()) {
        const scope_view = context.view(scope.node).javascript;

        const opens_a_module = scope_view.kind() == .internal_module or
            scope_view.kind() == .module;

        if (opens_a_module) {
            if (inside_ambient_declaration(scope_view)) return false;

            if (exported_from_namespace(context, .{
                .namespace_node = scope.node,
                .node = binding.node,
            })) return false;
        }
    }

    return true;
}

fn exported_from_namespace(
    context: *const Context,
    options: struct { namespace_node: u32, node: u32 },
) bool {
    assert(options.namespace_node < context.front.node_count());

    if (options.node >= context.front.node_count()) return false;

    var current = context.view(options.node).javascript;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return false;
        if (parent.index() <= options.namespace_node) return false;
        if (parent.kind() == .export_statement) return true;

        current = parent;
    }

    return false;
}

pub fn class_self_binding(context: *const Context, index: u32) ?u32 {
    assert(is_script(context));

    const semantic = semantic_of(context) orelse return null;

    assert(index < semantic.count());

    const held = semantic.at(index);
    if (held.kind != .class) return null;

    for (0..semantic.count()) |position| {
        const other: u32 = @intCast(position);
        if (other == index) continue;

        const candidate = semantic.at(other);
        if (candidate.kind != .class) continue;
        if (candidate.name.offset != held.name.offset) continue;
        if (candidate.name.length != held.name.length) continue;

        const scope = semantic.scope_at(candidate.scope);
        if (scope.kind != .class) continue;
        return other;
    }

    return null;
}

pub fn used_inside_with(context: *const Context, binding_index: u32) bool {
    assert(is_script(context));

    const semantic = semantic_of(context) orelse return false;

    assert(binding_index < semantic.count());

    const bindings = context.front.bindings();
    const held = semantic.at(binding_index);
    const held_name = context.span_text(held.name);
    var references = bindings.references_of(binding_index);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (crosses_with_body(context, semantic, .{
            .binding_scope = held.scope,
            .offset = reference.name.offset,
            .reference_scope = reference.scope,
        })) return true;
    }

    if (held_name.len == 0) return false;

    var spelled = context.names().references_named(held_name);

    for (0..bindings.reference_count()) |_| {
        const reference = bindings.reference_at(spelled.next() orelse return false);
        if (reference.resolution != .maybe) continue;
        if (reference.name.length != held.name.length) continue;
        if (!std.mem.eql(u8, context.span_text(reference.name), held_name)) continue;

        if (crosses_with_body(context, semantic, .{
            .binding_scope = held.scope,
            .offset = reference.name.offset,
            .reference_scope = reference.scope,
        })) return true;
    }

    return false;
}

fn crosses_with_body(
    context: *const Context,
    semantic: *const JavascriptSemantic,
    options: struct { binding_scope: u32, offset: u32, reference_scope: u32 },
) bool {
    assert(options.binding_scope < semantic.scope_count());
    assert(options.reference_scope < semantic.scope_count());

    var scopes = context.front.bindings().scopes_from(options.reference_scope);
    var crossed_with = false;

    for (0..scope_depth_max) |_| {
        const current = scopes.next() orelse return false;
        if (current == options.binding_scope) return crossed_with;

        const scope = semantic.scope_at(current);

        if (scope.kind == .with) {
            if (in_with_body(context, .{ .offset = options.offset, .with_node = scope.node })) {
                crossed_with = true;
            }
        }
    }

    return false;
}

fn in_with_body(context: *const Context, bounds: struct { offset: u32, with_node: u32 }) bool {
    assert(bounds.offset <= context.source.len);

    if (bounds.with_node >= context.front.node_count()) return true;

    const held = context.view(bounds.with_node).javascript;
    if (held.kind() != .with_statement) return true;

    const body = held.child_at(1) orelse return true;
    return body.span().contains(bounds.offset);
}

pub fn enclosing_loop(node: View) ?View {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    if (node.javascript.kind() == .for_in_statement) return node;

    var current = node.javascript;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return null;

        assert(parent.index() < current.index());

        switch (parent.kind()) {
            .for_in_statement, .for_statement => {
                const first = parent.child_first() orelse return null;
                if (first.index() == current.index()) return .{ .javascript = parent };
                return null;
            },
            .array_pattern,
            .lexical_declaration,
            .object_pattern,
            .pair_pattern,
            .rest_pattern,
            .variable_declaration,
            => current = parent,
            .assignment_pattern, .object_assignment_pattern, .variable_declarator => {
                const first = parent.child_first() orelse return null;
                if (first.index() != current.index()) return null;

                current = parent;
            },
            else => return null,
        }
    }

    return null;
}

pub fn is_catch_binding(context: *const Context, declaration: *const Declaration) bool {
    assert(is_script(context));
    assert(declaration.token < context.tokens.len);

    const semantic = semantic_of(context) orelse return false;
    const offset = context.tokens[declaration.token].offset;
    const index = binding_index_at(context, semantic, offset) orelse return false;

    return semantic.at(index).kind == .catch_parameter;
}

pub fn indexes(context: *const Context, declaration: *const Declaration) bool {
    assert(is_script(context));
    assert(declaration.token < context.tokens.len);

    if (declaration.kind == .function) return false;

    const semantic = semantic_of(context) orelse return false;
    const offset = context.tokens[declaration.token].offset;
    const target_index = binding_index_at(context, semantic, offset) orelse return false;
    const target = semantic.at(target_index);
    const target_name = context.span_text(target.name);
    const body = index_scan_span(context, declaration);
    const bindings = context.front.bindings();

    var older = bindings.binding_newest(
        target.scope,
        &.{ .name = target_name, .source = context.source },
    );

    for (0..semantic.count()) |_| {
        const index = older orelse return false;
        const name = context.span_text(semantic.at(index).name);
        const named = std.mem.eql(u8, name, target_name);

        if (named) {
            if (binding_indexes_in_span(context, bindings, index, body)) return true;
        }

        older = bindings.binding_older(index, &.{ .name = target_name, .source = context.source });
    }

    return false;
}

fn index_scan_span(context: *const Context, declaration: *const Declaration) Span {
    assert(declaration.node.span().end() <= context.source.len);

    if (declaration.parameter) {
        switch (declaration.node.category()) {
            .function, .lambda => return declaration.node.span(),
            else => {},
        }
    }

    const whole: Span = .{ .length = @intCast(context.source.len), .offset = 0 };
    var ancestors = declaration.node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return whole;

        switch (parent.category()) {
            .function, .lambda => return parent.span(),
            else => {},
        }
    }

    return whole;
}

fn binding_indexes_in_span(
    context: *const Context,
    bindings: scylla.Front.Bindings,
    binding_index: u32,
    span: Span,
) bool {
    assert(binding_index < bindings.count());
    assert(span.end() <= context.source.len);

    var references = bindings.references_of(binding_index);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;
        if (reference.name.offset < span.offset) continue;
        if (reference.name.end() > span.end()) continue;
        if (reference.node >= context.front.node_count()) continue;
        if (inside_subscript_index(context.view(reference.node).javascript, span)) return true;
    }

    return false;
}

fn inside_subscript_index(node: JavascriptView, limit: Span) bool {
    assert(node.index() < node.node_count());
    assert(node.span().offset >= limit.offset);

    var current = node;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return false;
        if (parent.span().offset < limit.offset) return false;
        if (parent.span().end() > limit.end()) return false;

        if (parent.kind() == .subscript_expression) {
            const object = parent.child_first() orelse return false;
            if (object.index() != current.index()) return true;
        }

        current = parent;
    }

    return false;
}

pub fn alias_rebinds(context: *const Context, binding: u32) bool {
    assert(is_script(context));
    assert(binding < context.front.bindings().count());

    const semantic = semantic_of(context) orelse return false;
    const held = semantic.at(binding);
    if (held.kind != .variable) return false;

    const bindings = context.front.bindings();
    const name = context.span_text(held.name);
    var older = bindings.binding_older(binding, &.{ .name = name, .source = context.source });

    for (0..semantic.count()) |_| {
        const index = older orelse return false;
        if (semantic.at(index).name.offset < held.name.offset) return true;

        older = bindings.binding_older(index, &.{ .name = name, .source = context.source });
    }

    return false;
}

pub fn binding_moves(
    context: *const Context,
    reading: SourceWrites.Reading,
    binding: u32,
    query: SourceWrites.Query,
) bool {
    assert(is_script(context));
    assert(query.after <= context.source.len);
    assert(binding < context.front.bindings().count());

    const semantic = semantic_of(context) orelse return false;
    const bindings = context.front.bindings();
    const held = semantic.at(binding);
    const name = context.span_text(held.name);

    var older = bindings.binding_newest(
        held.scope,
        &.{ .name = name, .source = context.source },
    );

    for (0..semantic.count()) |_| {
        const index = older orelse return false;
        const candidate = semantic.at(index);

        if (candidate.kind == .variable) {
            if (candidate.name.offset >= query.after) {
                if (reinitializes_in_owner(context, candidate.node, query.owner)) return true;
            }
        }

        if (reading.moves(context, index, query)) return true;

        older = bindings.binding_older(index, &.{ .name = name, .source = context.source });
    }

    return false;
}

pub fn is_file_variable(context: *const Context, binding: u32) bool {
    assert(is_script(context));
    assert(binding < context.front.bindings().count());

    const semantic = semantic_of(context) orelse return false;
    const held = semantic.at(binding);

    switch (semantic.scope_at(held.scope).kind) {
        .global, .module => {},
        else => return false,
    }

    return switch (held.kind) {
        .let, .variable => true,
        else => false,
    };
}

fn reinitializes_in_owner(context: *const Context, node: u32, owner: View) bool {
    assert(owner.span().end() <= context.source.len);

    if (node >= context.front.node_count()) return false;

    const declaring = context.view(node).declaring_of();
    const function = context.function_at(declaring.span().offset) orelse return false;
    if (function.index() != owner.index()) return false;

    return switch (declaring.javascript.kind()) {
        .variable_declarator => declarator: {
            const held = declaring.javascript.as_declarator() orelse break :declarator false;
            break :declarator held.value() != null;
        },
        .array_pattern,
        .assignment_pattern,
        .for_in_statement,
        .object_assignment_pattern,
        .object_pattern,
        .pair_pattern,
        .rest_pattern,
        => true,
        else => false,
    };
}

pub fn header_binds(
    context: *const Context,
    options: *const struct { node: View, value: View },
) bool {
    assert(is_script(context));
    assert(options.node.span().end() <= context.source.len);
    assert(options.value.index() > options.node.index());

    const declared = declared_offset(context, options.value);
    const text = options.value.text(context.source);
    var current = options.node.javascript;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return false;

        assert(parent.index() < current.index());

        switch (parent.kind().category()) {
            .function, .lambda => return false,
            else => {},
        }

        switch (parent.kind()) {
            .catch_clause, .for_in_statement, .for_statement => {
                const body = parent.children().last() orelse return false;

                const in_header = if (declared) |offset|
                    offset >= parent.span().offset and offset < body.span().offset
                else
                    header_target_names(context, parent, text);

                if (in_header) return true;
            },
            else => {},
        }

        current = parent;
    }

    return false;
}

fn declared_offset(context: *const Context, value: View) ?u32 {
    assert(value.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    const index = bindings.reference_bound_named(value.span()) orelse return null;

    const bound = switch (bindings.reference_at(index).resolution) {
        .bound => |held| held,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    if (bound >= bindings.count()) return null;
    return bindings.at(bound).name.offset;
}

fn header_target_names(context: *const Context, header: JavascriptView, text: []const u8) bool {
    assert(text.len > 0);
    assert(header.span().end() <= context.source.len);

    const target = header.child_first() orelse return false;

    for (context.tokens_in(target.span())) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), text)) return true;
    }

    return false;
}

fn rebuild_stub_fixture(
    fixture: *@import("testing.zig").Fixture,
    flavor: SourceType.Flavor,
    source: []const u8,
) !void {
    const classify = @import("classify.zig");

    assert(source.len > 0);
    assert(fixture.context.front.language == .typescript);

    const front = try fixture.harness.fronts.parse(
        .{ .flavor = flavor, .language = .typescript },
        source,
    );

    fixture.harness.tokens.clear();
    fixture.harness.tokens.push_slice(front.tokens());
    classify.vocabulary_bound(front, source, fixture.harness.tokens.slice());

    const tokens = fixture.harness.tokens.const_slice();

    try fixture.harness.pairs.build(.typescript, source, tokens);
    fixture.harness.tables.build(front, &fixture.context.conventions.returns());
    fixture.harness.enclosures.build(front, &fixture.harness.lines, source);
    fixture.harness.macro_openers.build(tokens, fixture.context.conventions);
    fixture.harness.token_index.build(tokens);
    fixture.harness.expectation_aliases = .of(.typescript, source, front.bindings());
    fixture.context.front = front;
    fixture.context.tokens = tokens;
}

fn expect_typescript_stub_names(
    comptime module: type,
    flavor: SourceType.Flavor,
    source: []const u8,
    names: []const []const u8,
) !void {
    const testing = @import("testing.zig");
    const Diagnostics = scylla.Diagnostics;
    const Sink = scylla.rule.Sink;

    assert(source.len > 0);
    assert(names.len <= std.math.maxInt(u32));

    var fixture: testing.Fixture = undefined;

    try fixture.init(.typescript, source);
    defer fixture.deinit();

    try rebuild_stub_fixture(&fixture, flavor, source);
    fixture.harness.registry.register(&module.rule);

    var diagnostics: Diagnostics = try .init(std.testing.allocator, .{
        .related_count_max = testing.limits.diagnostic_count_max,
        .row_count_max = testing.limits.diagnostic_count_max,
        .text_bytes_max = testing.limits.diagnostic_bytes_max,
    });

    defer diagnostics.deinit(std.testing.allocator);

    var sink = Sink.init(&.{
        .applicability = null,
        .code = module.rule.code,
        .diagnostics = &diagnostics,
        .file = scylla.FileID.of(0),
        .fixable = true,
        .fixes = &fixture.harness.fixes,
        .lines = &fixture.harness.lines,
        .rule_index = 0,
        .severity = module.rule.severity,
        .suppressions = &fixture.harness.suppressions,
    });

    module.run(&fixture.context, &sink);

    try std.testing.expectEqual(names.len, diagnostics.count());

    for (names, 0..) |expected, index| {
        const span = diagnostics.slice()[index].span;

        try std.testing.expectEqualStrings(expected, source[span.offset..span.end()]);
    }
}

test "TIGER-1008 class field initializer identifier does not report as a field name" {
    const big_endian_names = @import("naming.zig").big_endian_names;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "const shared_value = 1;\n" ++
        "const max_limit = 2;\n" ++
        "class Holder {\n" ++
        "    first = shared_value;\n" ++
        "    static fifth = max_limit;\n" ++
        "    #private_field = max_limit;\n" ++
        "    maxField = shared_value;\n" ++
        "}\n";

    const ts_source = "const mockRemote = 1;\n" ++
        "const MIN_EDITOR_HEIGHT = 2;\n" ++
        "class Base { remote = 0; }\n" ++
        "class Derived extends Base {\n" ++
        "    override remote = mockRemote;\n" ++
        "    private _editorHeight = MIN_EDITOR_HEIGHT;\n" ++
        "}\n";

    try testing.expect_anchors(big_endian_names, .javascript, source, &.{
        .{ 2, 7 },
        .{ 7, 5 },
    });

    try testing.expect_anchors(snake_case_names, .javascript, source, &.{
        .{ 7, 5 },
    });

    try testing.expect_anchors(big_endian_names, .typescript, ts_source, &.{
        .{ 2, 7 },
    });
}

test "TIGER-1009 destructuring keys stay quiet in nested, loop, catch, and default patterns" {
    const big_endian_names = @import("naming.zig").big_endian_names;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "function run(list, source) {\n" ++
        "    for (const { maxA: alpha } of list) { use(alpha); }\n" ++
        "    try { work(); } catch ({ maxC: gamma }) { use(gamma); }\n" ++
        "    let epsilon = 0;\n" ++
        "    [{ maxE: epsilon }] = list;\n" ++
        "    const [{ maxF: zeta }] = list;\n" ++
        "    const { outer: { maxG: eta } = {} } = source;\n" ++
        "    let mu = 0;\n" ++
        "    for ({ maxL: mu } of list) { use(mu); }\n" ++
        "    return [epsilon, zeta, eta, mu];\n" ++
        "}\n" ++
        "function renamed({ suggestionOutput: output } = {}) {\n" ++
        "    return output;\n" ++
        "}\n";

    try testing.expect_quiet(big_endian_names, .javascript, source);
    try testing.expect_quiet(snake_case_names, .javascript, source);
    try testing.expect_quiet(big_endian_names, .typescript, source);
    try testing.expect_quiet(snake_case_names, .typescript, source);
}

test "TIGER-1010 object literal keys inside parameter defaults report in js and ts" {
    const big_endian_names = @import("naming.zig").big_endian_names;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const js_source = "function tick(options = { maxCount: 1 }) { return options; }\n" ++
        "const arrow = (settings = { maxDepth: 2 }) => settings;\n";

    const ts_source = "interface S { maxRows: number; }\n" ++
        "function tick(options = { maxCount: 1 }) { return options; }\n" ++
        "class Panel {\n" ++
        "    constructor(private readonly settings: S = { maxRows: 2 }) {}\n" ++
        "}\n";

    try testing.expect_anchors(big_endian_names, .javascript, js_source, &.{
        .{ 1, 27 },
        .{ 2, 29 },
    });

    try testing.expect_anchors(snake_case_names, .javascript, js_source, &.{
        .{ 1, 27 },
        .{ 2, 29 },
    });

    try testing.expect_anchors(big_endian_names, .typescript, ts_source, &.{
        .{ 2, 27 },
        .{ 4, 50 },
    });

    try testing.expect_anchors(snake_case_names, .typescript, ts_source, &.{
        .{ 2, 27 },
        .{ 4, 50 },
    });
}

test "TIGER-1011 object key separated from colon by a comment still reports" {
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const testing = @import("testing.zig");
    const big_source = "export const table = { maxCount /* rows */: 1, maxRows: 2 };\n";
    const short_source = "export const table = { a /* comment */: () => 1 };\n";

    try testing.expect_anchors(big_endian_names, .javascript, big_source, &.{
        .{ 1, 24 },
        .{ 1, 48 },
    });

    try testing.expect_anchors(no_abbreviations, .javascript, short_source, &.{
        .{ 1, 24 },
    });
}

test "TIGER-1012 interface members stay quiet while signature parameters report" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "interface Loader {\n" ++
        "    loadItem(maxCount: number): void;\n" ++
        "    loadOther: (userId: string) => void;\n" ++
        "    get maxSize(): number;\n" ++
        "    maxLimit: number;\n" ++
        "    opts: string;\n" ++
        "}\n";

    try testing.expect_anchors(big_endian_names, .typescript, source, &.{.{ 2, 14 }});
    try testing.expect_anchors(snake_case_names, .typescript, source, &.{ .{ 2, 14 }, .{ 3, 17 } });
    try testing.expect_quiet(no_abbreviations, .typescript, source);
    try testing.expect_anchors(acronym_case, .typescript, source, &.{.{ 3, 17 }});
}

test "TIGER-1013 typescript index signature parameters report and rename safely" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "interface Table { [maxKey: string]: number; }\n" ++
        "type Shape = { [userId: string]: number };\n" ++
        "class Store { [pageUrl: string]: unknown; }\n" ++
        "type Mapped<T> = { [K in keyof T]: number };\n" ++
        "type Abbrev = { [opts: string]: number };\n";

    const fixed = "interface Table { [max_key: string]: number; }\n" ++
        "type Shape = { [user_id: string]: number };\n" ++
        "class Store { [page_url: string]: unknown; }\n" ++
        "type Mapped<T> = { [K in keyof T]: number };\n" ++
        "type Abbrev = { [opts: string]: number };\n";

    const respelled = "interface Self { [maxKey: string]: typeof maxKey; }\n";

    try testing.expect_anchors(big_endian_names, .typescript, source, &.{.{ 1, 20 }});

    try testing.expect_anchors(snake_case_names, .typescript, source, &.{
        .{ 1, 20 },
        .{ 2, 17 },
        .{ 3, 16 },
    });

    try testing.expect_anchors(no_abbreviations, .typescript, source, &.{.{ 5, 18 }});
    try testing.expect_anchors(acronym_case, .typescript, source, &.{ .{ 2, 17 }, .{ 3, 16 } });

    try testing.expect_fixed(
        snake_case_names,
        .typescript,
        &.{ .expected = fixed, .source = source },
        .unsafe,
    );

    try testing.expect_fixed(
        snake_case_names,
        .typescript,
        &.{ .expected = respelled, .source = respelled },
        .unsafe,
    );
}

test "TIGER-1014 typescript enum members report with parallel series carve-out" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "enum Mode {\n" ++
        "    maxValue = 1,\n" ++
        "    isStatic = 2,\n" ++
        "    Opts = 3,\n" ++
        "    userId = 4,\n" ++
        "    Up = 5,\n" ++
        "}\n";

    const parallel = "enum Party {\n    first_party = 1,\n    third_party = 2,\n}\n";
    const pair = "enum Bounds {\n    max_count = 1,\n    min_count = 2,\n}\n";

    try testing.expect_anchors(big_endian_names, .typescript, source, &.{.{ 2, 5 }});

    try testing.expect_anchors(snake_case_names, .typescript, source, &.{
        .{ 2, 5 },
        .{ 3, 5 },
        .{ 5, 5 },
    });

    try testing.expect_anchors(no_abbreviations, .typescript, source, &.{.{ 4, 5 }});
    try testing.expect_anchors(acronym_case, .typescript, source, &.{.{ 5, 5 }});
    try testing.expect_quiet(big_endian_names, .typescript, parallel);
    try testing.expect_anchors(big_endian_names, .typescript, pair, &.{ .{ 2, 5 }, .{ 3, 5 } });
}

test "TIGER-1015 typescript namespace names report across naming rules" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "export namespace SessionIdForCli {\n" ++
        "    export const value = 1;\n" ++
        "}\n" ++
        "export namespace maxSpace {\n" ++
        "    export const other = 2;\n" ++
        "}\n" ++
        "export namespace SessionOpts {\n" ++
        "    export const item = 3;\n" ++
        "}\n";

    try testing.expect_anchors(acronym_case, .typescript, source, &.{.{ 1, 18 }});
    try testing.expect_anchors(big_endian_names, .typescript, source, &.{.{ 4, 18 }});
    try testing.expect_anchors(snake_case_names, .typescript, source, &.{.{ 4, 18 }});
    try testing.expect_anchors(no_abbreviations, .typescript, source, &.{.{ 7, 18 }});
}

test "TIGER-1016 exported typescript namespace members withhold rename fixes" {
    const acronym_case = @import("naming.zig").acronym_case;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "export namespace Space {\n" ++
        "    export const maxValue = 1;\n" ++
        "    export function readValue() { return maxValue; }\n" ++
        "    const hiddenValue = 2;\n" ++
        "    export const used = hiddenValue;\n" ++
        "}\n" ++
        "namespace Local {\n" ++
        "    export const userId = 1;\n" ++
        "    const localId = userId;\n" ++
        "    export const read = localId;\n" ++
        "}\n";

    const expected_snake = "export namespace Space {\n" ++
        "    export const maxValue = 1;\n" ++
        "    export function readValue() { return maxValue; }\n" ++
        "    const hidden_value = 2;\n" ++
        "    export const used = hidden_value;\n" ++
        "}\n" ++
        "namespace Local {\n" ++
        "    export const userId = 1;\n" ++
        "    const local_id = userId;\n" ++
        "    export const read = local_id;\n" ++
        "}\n";

    const expected_acronym = "export namespace Space {\n" ++
        "    export const maxValue = 1;\n" ++
        "    export function readValue() { return maxValue; }\n" ++
        "    const hiddenValue = 2;\n" ++
        "    export const used = hiddenValue;\n" ++
        "}\n" ++
        "namespace Local {\n" ++
        "    export const userId = 1;\n" ++
        "    const localID = userId;\n" ++
        "    export const read = localID;\n" ++
        "}\n";

    try testing.expect_fixed(
        snake_case_names,
        .typescript,
        &.{ .expected = expected_snake, .source = source },
        .unsafe,
    );

    try testing.expect_fixed(
        acronym_case,
        .typescript,
        &.{ .expected = expected_acronym, .source = source },
        .unsafe,
    );
}

test "TIGER-1017 class rename updates self references inside the class body" {
    const acronym_case = @import("naming.zig").acronym_case;
    const testing = @import("testing.zig");

    const js_source = "function make_client() {\n" ++
        "    class HttpClient {\n" ++
        "        static make() { return new HttpClient(); }\n" ++
        "    }\n" ++
        "    return HttpClient.make();\n" ++
        "}\n";

    const js_fixed = "function make_client() {\n" ++
        "    class HTTPClient {\n" ++
        "        static make() { return new HTTPClient(); }\n" ++
        "    }\n" ++
        "    return HTTPClient.make();\n" ++
        "}\n";

    const ts_source = "function make_client(value: unknown) {\n" ++
        "    class HttpClient {\n" ++
        "        static is_one(): boolean { return value instanceof HttpClient; }\n" ++
        "        static make(): HttpClient { return new HttpClient(); }\n" ++
        "    }\n" ++
        "    return HttpClient.make();\n" ++
        "}\n";

    const ts_fixed = "function make_client(value: unknown) {\n" ++
        "    class HTTPClient {\n" ++
        "        static is_one(): boolean { return value instanceof HTTPClient; }\n" ++
        "        static make(): HTTPClient { return new HTTPClient(); }\n" ++
        "    }\n" ++
        "    return HTTPClient.make();\n" ++
        "}\n";

    try testing.expect_fixed(
        acronym_case,
        .javascript,
        &.{ .expected = js_fixed, .source = js_source },
        .unsafe,
    );

    try testing.expect_fixed(
        acronym_case,
        .typescript,
        &.{ .expected = ts_fixed, .source = ts_source },
        .unsafe,
    );
}

test "TIGER-1018 named function and class expressions receive rename fixes" {
    const acronym_case = @import("naming.zig").acronym_case;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const fn_source = "function outer() {\n" ++
        "    const run = function selfCall(depthLeft) {\n" ++
        "        return depthLeft > 0 ? selfCall(depthLeft - 1) : 0;\n" ++
        "    };\n" ++
        "    return run(3);\n" ++
        "}\n";

    const fn_fixed = "function outer() {\n" ++
        "    const run = function self_call(depth_left) {\n" ++
        "        return depth_left > 0 ? self_call(depth_left - 1) : 0;\n" ++
        "    };\n" ++
        "    return run(3);\n" ++
        "}\n";

    const class_source = "const Made = class HttpThing {\n" ++
        "    static make() { return new HttpThing(); }\n" ++
        "};\n";

    const class_fixed = "const Made = class HTTPThing {\n" ++
        "    static make() { return new HTTPThing(); }\n" ++
        "};\n";

    try testing.expect_fixed(
        snake_case_names,
        .javascript,
        &.{ .expected = fn_fixed, .source = fn_source },
        .unsafe,
    );

    try testing.expect_fixed(
        acronym_case,
        .javascript,
        &.{ .expected = class_fixed, .source = class_source },
        .unsafe,
    );
}

test "TIGER-1019 bindings read inside a with body withhold rename fixes" {
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "function with_scope(scopeObject) {\n" ++
        "    const maxWith = 1;\n" ++
        "    with (scopeObject) {\n" ++
        "        return maxWith;\n" ++
        "    }\n" ++
        "}\n";

    const expected = "function with_scope(scope_object) {\n" ++
        "    const maxWith = 1;\n" ++
        "    with (scope_object) {\n" ++
        "        return maxWith;\n" ++
        "    }\n" ++
        "}\n";

    try testing.expect_fixed(
        snake_case_names,
        .javascript,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "TIGER-1020 and TIGER-1021 javascript foreign alias forms and boundaries" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const exempt = "const maxValue = lib.maxValue\n" ++
        "var userId = lib.userId, plain = 2;\n" ++
        "const xhrFactory: { load?: () => void } = lib.xhrFactory;\n" ++
        "const typeParams = type.typeParams;\n" ++
        "const optValue = lib?.optValue;\n" ++
        "const response_copy = { statusText: response.statusText, maxRows: lib?.maxRows };\n" ++
        "class Panel {\n" ++
        "    lastFocusTime = options.lastFocusTime;\n" ++
        "}\n" ++
        "enum Sandbox {\n" ++
        "    maxSandboxMode = Other.maxSandboxMode,\n" ++
        "}\n";

    const reported = "const { _allKeys = defaults.allKeys } = proxy;\n" ++
        "const computed = { maxRows: lib.maxRows + 1 };\n";

    try testing.expect_quiet(big_endian_names, .typescript, exempt);
    try testing.expect_quiet(snake_case_names, .typescript, exempt);
    try testing.expect_quiet(acronym_case, .typescript, exempt);
    try testing.expect_anchors(snake_case_names, .javascript, reported, &.{
        .{ 1, 9 },
        .{ 2, 20 },
    });
}

test "TIGER-1022 private member leading hash is stripped before naming checks" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const testing = @import("testing.zig");

    const source = "class Counter {\n" ++
        "    #maxCount = 1;\n" ++
        "    #opts = {};\n" ++
        "    #ua = \"\";\n" ++
        "    #x = 0;\n" ++
        "    get #y() { return this.#x; }\n" ++
        "    #HttpClient = 1;\n" ++
        "}\n";

    try testing.expect_anchors(big_endian_names, .javascript, source, &.{.{ 2, 5 }});
    try testing.expect_anchors(no_abbreviations, .javascript, source, &.{ .{ 3, 5 }, .{ 4, 5 } });
    try testing.expect_anchors(acronym_case, .javascript, source, &.{.{ 7, 5 }});
}

test "TIGER-1023 const holding a class expression is judged as a variable name" {
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "const moduleCtor = class TestModule {};\n" ++
        "const c = class {};\n" ++
        "const maxCtor = class {};\n" ++
        "const TestModule = class {};\n";

    try testing.expect_anchors(snake_case_names, .typescript, source, &.{ .{ 1, 7 }, .{ 3, 7 } });
    try testing.expect_anchors(no_abbreviations, .typescript, source, &.{.{ 2, 7 }});
    try testing.expect_anchors(big_endian_names, .typescript, source, &.{.{ 3, 7 }});
}

test "TIGER-1024 and TIGER-1025 comparator exemption stays scoped to direct comparator args" {
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const testing = @import("testing.zig");

    const iife = "(function () {\n" ++
        "    lib.pair = function (a, b) { return a + b; };\n" ++
        "    return lib.sortBy;\n" ++
        "}());\n";

    const catch_source = "function compare_rows(list) {\n" ++
        "    try { run(); } catch (e) { return e; }\n" ++
        "    return list.sort((a, b) => {\n" ++
        "        try { return a - b; } catch (q) { return q; }\n" ++
        "    });\n" ++
        "}\n";

    const direct = "function order(list) {\n" ++
        "    list.sort(function (a, b) { return a - b; });\n" ++
        "    return list.sort((a, b) => a - b);\n" ++
        "}\n";

    try testing.expect_anchors(no_abbreviations, .javascript, iife, &.{ .{ 2, 26 }, .{ 2, 29 } });

    try testing.expect_anchors(no_abbreviations, .javascript, catch_source, &.{
        .{ 2, 27 },
        .{ 4, 38 },
    });

    try testing.expect_quiet(no_abbreviations, .javascript, direct);
}

test "TIGER-1026 and TIGER-1027 javascript index exemption resolves bindings and ast subscripts" {
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const testing = @import("testing.zig");

    const shadowing = "function outer(list) {\n" ++
        "    const n = 3;\n" ++
        "    function inner(n) { return list[n]; }\n" ++
        "    return inner(n);\n" ++
        "}\n";

    const bare_arrow = "function outer(table, list) {\n" ++
        "    const i = 0;\n" ++
        "    const first = table[i];\n" ++
        "    return [first, list.map(i => i + 1)];\n" ++
        "}\n";

    const subscripts = "class Box {\n" ++
        "    check(names, a, b, c, d, e, f, h, flag) {\n" ++
        "        const first = names?.[a];\n" ++
        "        const second = names![b];\n" ++
        "        const third = this[c];\n" ++
        "        const fourth = names[h];\n" ++
        "        const fifth = `${[d].join()}`;\n" ++
        "        if (flag) {} [e, f] = [f, e];\n" ++
        "        return [first, second, third, fourth, fifth];\n" ++
        "    }\n" ++
        "    protected [g]() {}\n" ++
        "}\n";

    const computed_owner = "function run(g) {\n" ++
        "    class Holder {\n" ++
        "        protected [g]() {}\n" ++
        "    }\n" ++
        "    return Holder;\n" ++
        "}\n";

    try testing.expect_anchors(no_abbreviations, .javascript, shadowing, &.{.{ 2, 11 }});
    try testing.expect_anchors(no_abbreviations, .typescript, bare_arrow, &.{.{ 4, 29 }});

    try testing.expect_anchors(no_abbreviations, .typescript, subscripts, &.{
        .{ 2, 27 },
        .{ 2, 30 },
        .{ 2, 33 },
    });

    try testing.expect_anchors(no_abbreviations, .typescript, computed_owner, &.{.{ 1, 14 }});
}

test "TIGER-1028 javascript loop header patterns are exempt while unbraced body var reports" {
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const testing = @import("testing.zig");

    const quiet = "function walk(rows, shown) {\n" ++
        "    for (const [p, [a, b]] of rows) { use(p, a, b); }\n" ++
        "    for (const { item: q } of shown) { use(q); }\n" ++
        "    for (const [[fn]] of rows) { use(fn); }\n" ++
        "    for (const [s = 1] of rows) { use(s); }\n" ++
        "    for (const { r } of shown) { use(r); }\n" ++
        "}\n";

    const body_variable = "function walk(shown) {\n" ++
        "    for (const k in shown) var c = k;\n" ++
        "    return c;\n" ++
        "}\n";

    try testing.expect_quiet(no_abbreviations, .javascript, quiet);
    try testing.expect_anchors(no_abbreviations, .javascript, body_variable, &.{.{ 2, 32 }});
}

test "TIGER-1031 javascript func, pkg, and args stay quiet except as private or compound" {
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const testing = @import("testing.zig");
    const quiet = "export function run(func, pkg, ...args) {\n    return [func, pkg, args];\n}\n";
    const sloppy = "function run(func, pkg, ...args) {\n    return [func, pkg, args];\n}\n";

    const reported = "class Held {\n" ++
        "    #func = 1;\n" ++
        "    #pkg = 2;\n" ++
        "    #args = 3;\n" ++
        "    args_list = [];\n" ++
        "    my_func = 4;\n" ++
        "    pkg_name = \"\";\n" ++
        "}\n";

    try testing.expect_quiet(no_abbreviations, .javascript, quiet);
    try testing.expect_quiet(no_abbreviations, .typescript, quiet);
    try testing.expect_quiet(no_abbreviations, .typescript, sloppy);

    try testing.expect_anchors(no_abbreviations, .javascript, sloppy, &.{ .{ 1, 20 }, .{ 1, 28 } });

    try testing.expect_anchors(no_abbreviations, .javascript, reported, &.{
        .{ 2, 5 },
        .{ 3, 5 },
        .{ 4, 5 },
        .{ 5, 5 },
        .{ 6, 5 },
        .{ 7, 5 },
    });
}

test "TIGER-1034 typescript overloads report once while signature parameters report per signature" {
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "export function readValue(firstArg: string): string;\n" ++
        "export function readValue(secondArg: number): number;\n" ++
        "export function readValue(input: any): any { return input; }\n" ++
        "export class Reader {\n" ++
        "    readItem(itemOne: string): string;\n" ++
        "    readItem(itemTwo: number): number;\n" ++
        "    readItem(input: any): any { return input; }\n" ++
        "    get maxValue(): number { return 1; }\n" ++
        "    set maxValue(nextVal: number) { use(nextVal); }\n" ++
        "}\n";

    try testing.expect_anchors(snake_case_names, .typescript, source, &.{
        .{ 1, 17 },
        .{ 1, 27 },
        .{ 2, 27 },
        .{ 5, 14 },
        .{ 6, 14 },
        .{ 9, 18 },
        .{ 5, 5 },
        .{ 8, 9 },
        .{ 9, 9 },
    });
}

test "TIGER-1037 javascript import attribute keys stay quiet across naming rules" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "import data from \"./data.json\" with {\n" ++
        "    type: \"json\",\n" ++
        "    attr: \"x\",\n" ++
        "    maxSize: \"1\",\n" ++
        "    userId: \"2\",\n" ++
        "};\n";

    try testing.expect_quiet(big_endian_names, .javascript, source);
    try testing.expect_quiet(snake_case_names, .javascript, source);
    try testing.expect_quiet(no_abbreviations, .javascript, source);
    try testing.expect_quiet(acronym_case, .javascript, source);
}

test "TIGER-1040 declaration files and declare statements exempt declared names but keep params" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const stub = "export declare function readFileSync(" ++
        "maxCount: number, userId: string): string;\n" ++
        "export declare const maxBufferLength: number;\n" ++
        "export namespace HttpApi { export const optsCount: number; }\n" ++
        "export function helperSync(bufLen: number): void;\n";

    const ambient = "declare function getComputedStyle(elementValue: number): unknown;\n" ++
        "declare const maxListeners: number;\n" ++
        "declare module \"pkg\" {\n" ++
        "    export namespace HttpApi {\n" ++
        "        const maxShown: number;\n" ++
        "    }\n" ++
        "}\n";

    for ([_]SourceType.Flavor{ .stub, .stub_module, .stub_commonjs }) |flavor| {
        try expect_typescript_stub_names(big_endian_names, flavor, stub, &.{"maxCount"});
        try expect_typescript_stub_names(snake_case_names, flavor, stub, &.{
            "maxCount",
            "userId",
            "bufLen",
        });

        try expect_typescript_stub_names(no_abbreviations, flavor, stub, &.{"bufLen"});
        try expect_typescript_stub_names(acronym_case, flavor, stub, &.{"userId"});
    }

    try testing.expect_quiet(big_endian_names, .typescript, ambient);
    try testing.expect_anchors(snake_case_names, .typescript, ambient, &.{.{ 1, 35 }});
    try testing.expect_quiet(acronym_case, .typescript, ambient);
}

test "TIGER-1046 javascript runtime, dom, and custom element hooks stay quiet where dictated" {
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const quiet = "class Money {\n" ++
        "    toString() { return \"\"; }\n" ++
        "    valueOf() { return 0; }\n" ++
        "    toLocaleString() { return \"\"; }\n" ++
        "    toJSON() { return {}; }\n" ++
        "    handleEvent() {}\n" ++
        "}\n" ++
        "const listener = { toString() {}, toJSON() {}, handleEvent() {} };\n" ++
        "class Widget extends HTMLElement {\n" ++
        "    static observedAttributes = [\"open\"];\n" ++
        "    connectedCallback() {}\n" ++
        "    disconnectedCallback() {}\n" ++
        "    adoptedCallback() {}\n" ++
        "    attributeChangedCallback() {}\n" ++
        "}\n";

    const reported = "function toString() {}\n" ++
        "class Plain {\n" ++
        "    #toString() {}\n" ++
        "    connectedCallback() {}\n" ++
        "}\n" ++
        "class Child extends HTMLElement {\n" ++
        "    observedAttributes = [];\n" ++
        "}\n";

    try testing.expect_quiet(snake_case_names, .javascript, quiet);

    try testing.expect_anchors(snake_case_names, .javascript, reported, &.{
        .{ 1, 10 },
        .{ 7, 5 },
        .{ 3, 5 },
        .{ 4, 5 },
    });
}

test "TIGER-1047 this, exports, and prototype assignments stay out of javascript field corpus" {
    const big_endian_names = @import("naming.zig").big_endian_names;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "function Counter() {\n" ++
        "    this.maxCount = 0;\n" ++
        "}\n" ++
        "class Holder {\n" ++
        "    constructor() {\n" ++
        "        this.maxRows = 1;\n" ++
        "    }\n" ++
        "}\n" ++
        "exports.maxSize = 1;\n" ++
        "Counter.prototype.readValue = function () {};\n";

    try testing.expect_quiet(big_endian_names, .javascript, source);
    try testing.expect_quiet(snake_case_names, .javascript, source);
}

test "TIGER-1049 import bindings and statement labels stay out of the naming corpus" {
    const acronym_case = @import("naming.zig").acronym_case;
    const big_endian_names = @import("naming.zig").big_endian_names;
    const no_abbreviations = @import("naming.zig").no_abbreviations;
    const snake_case_names = @import("naming.zig").snake_case_names;
    const testing = @import("testing.zig");

    const source = "import { readFile as rf, maxCount as maxItem } from \"fs\";\n" ++
        "import * as nodePath from \"path\";\n" ++
        "import fooBar from \"foo-bar\";\n" ++
        "import httpClient from \"http\";\n" ++
        "outerLoop: while (true) {\n" ++
        "    break outerLoop;\n" ++
        "}\n";

    try testing.expect_quiet(big_endian_names, .javascript, source);
    try testing.expect_quiet(snake_case_names, .javascript, source);
    try testing.expect_quiet(no_abbreviations, .javascript, source);
    try testing.expect_quiet(acronym_case, .javascript, source);
}
