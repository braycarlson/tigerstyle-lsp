const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const JsSemantic = @typeInfo(@FieldType(scylla.Front.Bindings, "javascript")).pointer.child;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const PythonReference = scylla.python.Semantic.Reference;
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const ScopeKind = enum {
    class,
    function,
    module,
};

const GlobalUse = struct {
    name: []const u8,
    scope: u32,
    scope_node: u32,
};

const JsMember = struct {
    name: []const u8,
    object: JsView,
};

const PythonHost = enum {
    either,
    module,
    namespace,
    none,

    fn holds_attributes(host: PythonHost) bool {
        return switch (host) {
            .either, .module => true,
            .namespace, .none => false,
        };
    }

    fn holds_items(host: PythonHost) bool {
        return switch (host) {
            .either, .namespace => true,
            .module, .none => false,
        };
    }
};

const PythonNameStep = union(enum) {
    alias: PythonView,
    builtins_either,
    builtins_module,
    none,
};

const PythonSysStep = union(enum) {
    alias: PythonView,
    none,
    sys_module,
    sys_modules,
};

const ScopeTarget = struct {
    kind: ScopeKind,
    view: ?View,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Declare variables at the smallest possible scope, and minimize the " ++
                "number of variables in scope, to reduce the probability that variables are " ++
                "misused.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 6: \"Data objects must be declared at the smallest possible " ++
                "level of scope.\"",
        },
    },
    .code = "TS013",
    .default_on = true,
    .description = "A function does not rebind module state, so its effects stay in its return " ++
        "value.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-global-statement",
    .severity = .warning,
    .summary = "`global` widens scope; pass values instead",
    .url = "",
};

const alias_depth_max: u32 = 8;
const arguments_word = "arguments";
const attribute_functions = [_][]const u8{ "delattr", "setattr" };
const attribute_methods = [_][]const u8{ "__delattr__", "__setattr__" };
const builtins_dunder_name = "__builtins__";
const builtins_module_name = "builtins";
const class_rebind_message = "the class body rebinds module state";
const dunder_dictionary_name = "__dict__";
const dunder_name_word = "__name__";
const function_rebind_message = "the function rebinds module state";
const global_host_message = "the function rebinds global state by name";
const global_word = "global";
const globals_name = "globals";
const js_default_member = "default";
const js_host_chain_names = [_][]const u8{ "global", "globalThis", "self", "window" };
const js_index_stem = "index";

const js_module_extensions = [_][]const u8{
    "",
    ".cjs",
    ".cts",
    ".js",
    ".jsx",
    ".mjs",
    ".mts",
    ".ts",
    ".tsx",
};

const js_object_mutators = [_][]const u8{ "assign", "defineProperties", "defineProperty" };
const js_reflect_mutators = [_][]const u8{ "defineProperty", "deleteProperty", "set" };
const js_require_name = "require";
const js_target_stack_max: u32 = 64;
const js_target_steps_max: u32 = 256;
const local_namespace_names = [_][]const u8{ "locals", "vars" };

const module_global_message = "the global statement at module level is not needed and can be " ++
    "deleted";

const modules_name = "modules";
const paren_peel_max: u32 = 16;
const sys_module_name = "sys";
const target_depth_max: u32 = 32;
const unused_global_message = "the global statement is not needed and can be deleted";
const namespace_function = "vars";

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    switch (context.front.language) {
        .javascript, .typescript => javascript_run(context, sink),
        .python => python_run(context, sink),
        else => {},
    }
}

fn javascript_run(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    for (0..context.front.node_count()) |position| {
        const view = context.view(@intCast(position)).javascript;

        switch (view.kind()) {
            .assignment_expression, .augmented_assignment_expression => {
                if (!js_inside_function_body(view)) continue;

                const lhs = view.child_first() orelse continue;

                js_report_target(context, sink, lhs);
            },
            .update_expression => {
                if (!js_inside_function_body(view)) continue;

                const operand = view.child_first() orelse continue;

                js_report_target(context, sink, operand);
            },
            .for_in_statement => {
                if (!js_inside_function_body(view)) continue;
                if (js_for_in_declares(context, view)) continue;

                const target = view.child_first() orelse continue;

                js_report_target(context, sink, target);
            },
            .unary_expression => {
                if (!view.holds(.delete_keyword)) continue;
                if (!js_inside_function_body(view)) continue;

                const operand = view.child_first() orelse continue;

                if (js_host_member_anchor(context, operand)) |anchor| {
                    sink.report(anchor, global_host_message);

                    continue;
                }

                const unwrapped = js_unwrap_expression(operand);
                if (unwrapped.kind() != .identifier_node) continue;

                if (js_is_implicit_global_target(context, unwrapped, false)) {
                    sink.report(unwrapped.span(), global_host_message);
                }
            },
            .call_expression => {
                if (!js_inside_function_body(view)) continue;

                const anchor = js_mutating_host_call_anchor(context, view) orelse continue;

                sink.report(anchor, global_host_message);
            },
            else => {},
        }
    }
}

fn js_inside_function_body(node: JsView) bool {
    assert(node.index() < node.node_count());

    var child = node.under_boundary();

    for (0..node.node_count()) |_| {
        const held = child.parent() orelse return false;

        switch (held.kind()) {
            .arrow_function,
            .class_static_block,
            .function_declaration,
            .function_expression,
            .generator_function,
            .generator_function_declaration,
            .method_definition,
            => return true,
            .field_definition, .public_field_definition => {
                if (held.token_first(.equal)) |equal| {
                    if (child.token_start() > equal) return true;
                }
            },
            else => {},
        }

        child = held.under_boundary();
    }

    assert(child.index() < node.node_count());

    return false;
}

fn js_for_in_declares(context: *const Context, loop: JsView) bool {
    assert(loop.kind() == .for_in_statement);
    assert(loop.index() < loop.node_count());

    const target = loop.child_first() orelse return true;
    const stop = target.token_start();

    assert(loop.token_start() <= stop);

    for (loop.token_start()..stop) |position| {
        const index: u32 = @intCast(position);

        switch (loop.token_kind(index)) {
            .const_keyword, .let_keyword, .var_keyword => return true,
            .identifier => {
                if (std.mem.eql(u8, context.text(loop.token_at(index)), "using")) return true;
            },
            else => {},
        }
    }

    return false;
}

fn js_report_target(context: *const Context, sink: *Sink, root: JsView) void {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var stack: [js_target_stack_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..js_target_steps_max) |_| {
        if (count == 0) return;

        count -= 1;

        const current = js_unwrap_expression(stack[count]);

        switch (current.kind()) {
            .member_expression, .subscript_expression => {
                if (js_host_member_anchor(context, current)) |anchor| {
                    sink.report(anchor, global_host_message);
                }
            },
            .identifier_node, .shorthand_property_identifier_pattern => {
                if (js_is_implicit_global_target(context, current, true)) {
                    sink.report(current.span(), global_host_message);
                }
            },
            .array_pattern, .object_pattern => js_push_children_reversed(&stack, &count, current),
            .pair_pattern => {
                if (current.child_at(1)) |value| js_push_node(&stack, &count, value);
            },
            .assignment_pattern, .object_assignment_pattern, .rest_pattern => {
                if (current.child_first()) |inner| js_push_node(&stack, &count, inner);
            },
            else => {},
        }
    }
}

fn js_push_node(stack: *[js_target_stack_max]JsView, count: *u32, node: JsView) void {
    assert(count.* <= js_target_stack_max);
    assert(node.index() < node.node_count());

    if (count.* >= js_target_stack_max) return;

    stack[count.*] = node;
    count.* += 1;
}

fn js_push_children_reversed(
    stack: *[js_target_stack_max]JsView,
    count: *u32,
    parent: JsView,
) void {
    assert(count.* <= js_target_stack_max);
    assert(parent.index() < parent.node_count());

    var items: [js_target_stack_max]JsView = undefined;
    var total: u32 = 0;
    var children = parent.children();

    for (0..js_target_stack_max) |_| {
        const child = children.next() orelse break;

        items[total] = child;
        total += 1;
    }

    for (0..total) |step| {
        js_push_node(stack, count, items[total - 1 - step]);
    }
}

fn js_host_member_anchor(context: *const Context, expression: JsView) ?Span {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const target = js_unwrap_expression(expression);
    const member = target.as_member() orelse return null;
    const object = js_unwrap_expression(member.object() orelse return null);

    return js_host_anchor(context, object);
}

pub fn js_host_anchor(context: *const Context, expression: JsView) ?Span {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const root = js_peel_host_chain(context, expression) orelse return null;
    if (root.kind() != .identifier_node) return null;
    if (!js_reaches_host(context, root)) return null;

    return root.span();
}

fn js_reaches_host(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var pending: [js_target_stack_max]JsView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..js_target_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = js_peel_host_chain(context, pending[count]) orelse continue;

        switch (current.kind()) {
            .binary_expression => js_push_operands(&pending, &count, current),
            .call_expression => if (js_requires_host(context, current)) return true,
            .identifier_node => {
                if (js_is_active_host(context, current)) return true;

                if (js_const_alias_initializer(context, current)) |value| {
                    js_push_node(&pending, &count, value);
                }
            },
            .sequence_expression => {
                if (current.children().last()) |last| js_push_node(&pending, &count, last);
            },
            .ternary_expression => {
                if (current.child_at(1)) |met| js_push_node(&pending, &count, met);
                if (current.child_at(2)) |unmet| js_push_node(&pending, &count, unmet);
            },
            else => {},
        }
    }

    return false;
}

fn js_push_operands(
    stack: *[js_target_stack_max]JsView,
    count: *u32,
    binary: JsView,
) void {
    assert(count.* <= js_target_stack_max);
    assert(binary.kind() == .binary_expression);

    const right = binary.child_at(1) orelse return;

    if (binary.holds(.ampersand_ampersand)) {
        js_push_node(stack, count, right);

        return;
    }

    const either = binary.holds(.bar_bar) or binary.holds(.question_question);
    if (!either) return;

    js_push_node(stack, count, right);

    if (binary.child_first()) |left| js_push_node(stack, count, left);
}

fn js_peel_host_chain(context: *const Context, expression: JsView) ?JsView {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = js_unwrap_expression(expression);

    for (0..alias_depth_max) |_| {
        switch (current.kind()) {
            .member_expression, .subscript_expression => {
                const access = js_member_access(context, current) orelse return null;
                if (!scan.word_in(&js_host_chain_names, access.name)) return null;

                current = js_unwrap_expression(access.object);
            },
            else => return current,
        }
    }

    return null;
}

fn js_const_alias_initializer(context: *const Context, ident: JsView) ?JsView {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    const semantic = switch (context.front.bindings()) {
        .javascript => |held| held,
        else => return null,
    };

    const reference = semantic.reference_bound_named(ident.span()) orelse return null;
    const bound = semantic.reference_at(reference).resolution.bound;
    const binding = semantic.at(bound);
    if (binding.kind != .@"const") return null;
    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).javascript;
    const declaration = if (node.kind() == .variable_declarator)
        node
    else
        node.parent() orelse return null;
    if (declaration.kind() != .variable_declarator) return null;

    const declarator = declaration.as_declarator() orelse return null;
    const target = declarator.target() orelse return null;
    if (target.kind() != .identifier_node) return null;

    const value = declarator.value() orelse return null;
    if (value.span().offset == ident.span().offset) return null;
    return value;
}

fn js_mutating_host_call_anchor(context: *const Context, call_node: JsView) ?Span {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return null;
    const callee = js_unwrap_expression(call.callee() orelse return null);
    const access = js_member_access(context, callee) orelse return null;
    const owner = js_unwrap_expression(access.object);
    if (owner.kind() != .identifier_node) return null;
    if (context.front.bindings().reference_bound_named(owner.span()) != null) return null;

    const owner_name = owner.text(context.source);
    var needs_second = false;

    if (std.mem.eql(u8, owner_name, "Object")) {
        if (!scan.word_in(&js_object_mutators, access.name)) return null;

        needs_second = std.mem.eql(u8, access.name, "assign");
    } else if (std.mem.eql(u8, owner_name, "Reflect")) {
        if (!scan.word_in(&js_reflect_mutators, access.name)) return null;
    } else {
        return null;
    }

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return null);

    if (needs_second) {
        if (arguments.next() == null) return null;
    }

    return js_host_anchor(context, first);
}

fn js_is_active_host(context: *const Context, ident: JsView) bool {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    const listed = scan.word_listed(
        context.conventions.global_host_names,
        ident.text(context.source),
    );

    const semantic = switch (context.front.bindings()) {
        .javascript => |held| held,
        else => return listed,
    };

    const reference = semantic.reference_bound_named(ident.span()) orelse return listed;
    const bound = semantic.reference_at(reference).resolution.bound;
    const binding = semantic.at(bound);

    switch (binding.kind) {
        .import, .import_default, .import_namespace => return js_imports_host(context, bound),
        .parameter => return listed,
        else => {},
    }

    if (!listed) return false;
    if (js_binding_is_ambient(context, binding.node)) return binding.scope == 0;
    if (binding.kind != .@"const") return false;
    return js_imports_host(context, bound);
}

fn js_imports_host(context: *const Context, bound: u32) bool {
    assert(bound < context.front.bindings().count());
    assert(context.front.language == .javascript or context.front.language == .typescript);

    var facts = context.facts_of(bound);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return false;
        if (!fact.kind.imports()) continue;
        if (!js_module_is_host(context, context.span_text(fact.specifier))) return false;

        const remote = fact.remote_span() orelse return true;
        const member = safety.unquoted(context.span_text(remote));
        if (std.mem.eql(u8, member, js_default_member)) return true;
        return scan.word_listed(context.conventions.global_host_names, member);
    }

    return false;
}

fn js_requires_host(context: *const Context, call_node: JsView) bool {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return false;
    const callee = js_unwrap_expression(call.callee() orelse return false);
    if (callee.kind() != .identifier_node) return false;
    if (!std.mem.eql(u8, callee.text(context.source), js_require_name)) return false;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return false);
    if (first.kind() != .string_node) return false;
    return js_module_is_host(context, safety.unquoted(first.text(context.source)));
}

fn js_module_is_host(context: *const Context, specifier: []const u8) bool {
    assert(specifier.len <= context.source.len);
    assert(js_index_stem.len > 0);

    var rest = specifier;

    for (0..2) |_| {
        const start = if (std.mem.findScalarLast(u8, rest, '/')) |slash| slash + 1 else 0;
        const segment = rest[start..];
        const stem = segment[0 .. std.mem.findScalar(u8, segment, '.') orelse segment.len];
        if (!scan.word_in(&js_module_extensions, segment[stem.len..])) return false;

        if (scan.word_listed(context.conventions.global_host_names, stem)) return true;
        if (!std.mem.eql(u8, stem, js_index_stem)) return false;
        if (start == 0) return false;

        rest = rest[0 .. start - 1];
    }

    return false;
}

fn js_is_implicit_global_target(
    context: *const Context,
    ident: JsView,
    require_store: bool,
) bool {
    assert(ident.index() < ident.node_count());
    assert(ident.span().end() <= context.source.len);

    const text = ident.text(context.source);
    if (std.mem.eql(u8, text, arguments_word)) return false;

    const semantic = switch (context.front.bindings()) {
        .javascript => |held| held,
        else => return false,
    };

    const span = ident.span();

    if (semantic.reference_bound_named(span)) |reference_index| {
        const reference = semantic.reference_at(reference_index);

        if (require_store) {
            if (reference.context != .store) return false;
        }

        const binding = semantic.at(reference.resolution.bound);
        if (binding.scope != 0) return false;
        return js_only_ambient_in_scope(context, semantic, 0, text);
    }

    const references = semantic.reference_slice();

    for (references) |reference| {
        if (reference.name.offset < span.offset) continue;

        if (reference.name.offset > span.offset) {
            if (semantic.references_sorted) break;

            continue;
        }

        if (reference.name.length != span.length) continue;

        if (require_store) {
            if (reference.context != .store) continue;
        }

        return reference.resolution == .unresolved;
    }

    return false;
}

fn js_only_ambient_in_scope(
    context: *const Context,
    semantic: *const JsSemantic,
    scope_index: u32,
    name: []const u8,
) bool {
    assert(scope_index < semantic.scope_count());
    assert(name.len > 0);

    var found = false;

    for (semantic.binding_slice()) |binding| {
        if (binding.scope != scope_index) continue;
        if (!binding.kind.binds_in(.value)) continue;
        if (!std.mem.eql(u8, binding.name.text(context.source), name)) continue;
        if (!js_binding_is_ambient(context, binding.node)) return false;

        found = true;
    }

    return found;
}

fn js_binding_is_ambient(context: *const Context, binding_node: u32) bool {
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (binding_node >= context.front.node_count()) return false;

    var current: ?JsView = context.view(binding_node).javascript;

    for (0..target_depth_max) |_| {
        const held = current orelse return false;
        if (held.kind() == .ambient_declaration) return true;

        current = held.parent();
    }

    return false;
}

fn js_member_access(context: *const Context, node: JsView) ?JsMember {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const member = node.as_member() orelse return null;
    const object = member.object() orelse return null;
    const property = member.property() orelse return null;

    if (node.kind() == .member_expression) {
        switch (property.kind()) {
            .identifier_node, .property_identifier => return .{
                .name = property.text(context.source),
                .object = object,
            },
            else => return null,
        }
    }

    const key = js_unwrap_expression(property);

    const name = switch (key.kind()) {
        .string_node => safety.unquoted(key.text(context.source)),
        .template_string => if (key.child_first_of(.template_substitution) == null)
            safety.unquoted(key.text(context.source))
        else
            return null,
        else => return null,
    };

    return .{ .name = name, .object = object };
}

fn js_unwrap_expression(root: JsView) JsView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..paren_peel_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse break,
            .type_assertion => {
                var children = current.children();
                _ = children.next() orelse break;
                current = children.next() orelse break;
            },
            else => break,
        }
    }

    assert(current.index() >= root.index());

    return current;
}

fn global_statement_message(context: *const Context, index: u32) []const u8 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.global));

    const target = enclosing_scope(context, index);
    if (target.kind == .module) return module_global_message;

    const scope_view = target.view orelse return unused_global_message;

    if (!global_rebinds_in_scope(context, index, scope_view)) return unused_global_message;

    return switch (target.kind) {
        .class => class_rebind_message,
        .function => function_rebind_message,
        .module => unreachable,
    };
}

fn enclosing_scope(context: *const Context, index: u32) ScopeTarget {
    assert(index < context.tokens.len);
    assert(context.front.language == .python);

    const token = context.tokens[index];
    const node = context.view_at(.declaration, token.offset) orelse {
        if (context.function_at(token.offset)) |held| return .{ .kind = .function, .view = held };
        return .{ .kind = .module, .view = null };
    };

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse break;

        switch (parent.category()) {
            .function, .lambda => return .{ .kind = .function, .view = parent },
            .@"struct" => return .{ .kind = .class, .view = parent },
            else => {},
        }
    }

    return .{ .kind = .module, .view = null };
}

fn global_rebinds_in_scope(context: *const Context, keyword: u32, scope_view: View) bool {
    assert(keyword < context.tokens.len);
    assert(context.tokens[keyword].is_keyword(.global));

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return true,
    };

    const scope_id = context.scopes().first(scope_view.index()) orelse return true;
    const end = stream.statement_end(context.tokens, keyword + 1);

    assert(end > keyword);

    for (context.tokens[keyword + 1 .. end]) |held| {
        if (held.kind != .identifier) continue;

        if (scope_rebinds_global(context, semantic, &.{
            .name = context.text(held),
            .scope = scope_id,
            .scope_node = scope_view.index(),
        })) return true;
    }

    return false;
}

fn scope_rebinds_global(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const GlobalUse,
) bool {
    assert(options.name.len > 0);
    assert(options.scope < semantic.scope_count());

    const span = context.view(options.scope_node).span();
    var declared = context.bindings_within(options.name, span);

    for (0..semantic.count()) |_| {
        const index = declared.next() orelse break;
        if (binding_rebinds_global(context, semantic, options, index)) return true;
    }

    var tokens = context.identifiers(options.name, span);

    for (0..tokens.rows.len) |_| {
        const token = context.tokens[tokens.next() orelse break];
        if (reference_rebinds_global(semantic, options, token.span())) return true;
    }

    return false;
}

fn binding_rebinds_global(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const GlobalUse,
    index: u32,
) bool {
    assert(index < semantic.count());
    assert(options.scope < semantic.scope_count());

    const binding = &semantic.binding_slice()[index];

    if (binding.kind == .deletion) {
        if (binding.scope == options.scope) return true;
    }

    if (binding.scope != 0) return false;
    if (!binding.extension.flags.redirected) return false;
    if (binding.kind == .annotation) return false;

    const owner = lexical_owner_node(context, binding.node, binding.kind == .named);

    return owner == options.scope_node;
}

fn reference_rebinds_global(
    semantic: *const PythonSemantic,
    options: *const GlobalUse,
    name: Span,
) bool {
    assert(name.length == options.name.len);
    assert(options.scope < semantic.scope_count());

    const references = semantic.reference_slice();

    const start = if (semantic.references_sorted)
        std.sort.partitionPoint(PythonReference, references, name.offset, reference_before)
    else
        0;

    for (references[start..]) |*reference| {
        if (reference.name.offset != name.offset) {
            if (semantic.references_sorted) return false;

            continue;
        }

        if (reference.name.length != name.length) continue;
        if (reference.scope != options.scope) continue;

        switch (reference.context) {
            .delete, .store => return true,
            .load => {},
        }
    }

    return false;
}

fn reference_before(offset: u32, reference: PythonReference) bool {
    assert(offset < std.math.maxInt(u32));

    return reference.name.offset < offset;
}

fn lexical_owner_node(context: *const Context, node: u32, is_walrus: bool) ?u32 {
    assert(node < context.front.node_count());
    assert(context.front.language == .python);

    var current = context.view(node).python.parent();

    for (0..target_depth_max) |_| {
        const held = current orelse return null;

        switch (held.kind()) {
            .async_function_def, .class_def, .function_def, .lambda, .module => {
                return held.index();
            },
            .dict_comp, .generator_exp, .list_comp, .set_comp => {
                if (!is_walrus) return held.index();
            },
            else => {},
        }

        current = held.parent();
    }

    return null;
}

fn python_run(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    for (context.tokens, 0..) |token, position| {
        if (!token.is_keyword(.global)) continue;
        if (!std.mem.eql(u8, context.text(token), global_word)) continue;

        sink.report(token.span(), global_statement_message(context, @intCast(position)));
    }

    for (0..context.front.node_count()) |position| {
        const view = context.view(@intCast(position)).python;

        switch (view.kind()) {
            .attribute, .subscript => python_report_store(context, sink, view),
            .call => python_report_call(context, sink, view),
            else => {},
        }
    }
}

fn python_report_store(context: *const Context, sink: *Sink, target: PythonView) void {
    assert(context.front.language == .python);
    assert(target.kind() == .attribute or target.kind() == .subscript);

    if (!is_store_or_delete_target(target)) return;

    const owner = target.child_first() orelse return;
    const host = python_host_of(context, owner);

    const stored = switch (target.kind()) {
        .attribute => host.holds_attributes(),
        else => host.holds_items(),
    };

    if (stored) python_report(sink, owner);
}

fn python_report_call(context: *const Context, sink: *Sink, call_node: PythonView) void {
    assert(context.front.language == .python);
    assert(call_node.kind() == .call);

    const call = call_node.as_call() orelse return;
    const callee = peel_python_expression(call.callee() orelse return);

    if (python_builtin_named(context, callee)) |name| {
        if (scan.word_in(&attribute_functions, name)) {
            var arguments = call.arguments();
            const first = arguments.next() orelse return;

            if (python_host_of(context, first).holds_attributes()) python_report(sink, callee);

            return;
        }
    }

    if (callee.kind() != .attribute) return;

    const owner = callee.child_first() orelse return;
    const member = python_member_of(context, callee) orelse return;
    const argued = call_node.children().count() > 1;

    if (scan.word_in(&attribute_methods, member)) {
        if (!argued) return;
        if (python_host_of(context, owner).holds_attributes()) python_report(sink, owner);

        return;
    }

    if (!safety.is_mutator_name(context, member, argued)) return;
    if (python_host_of(context, owner).holds_items()) python_report(sink, owner);
}

fn python_report(sink: *Sink, root: PythonView) void {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    if (!python_runs_in_function(root)) return;

    var current = root;

    for (0..root.node_count()) |_| {
        current = peel_python_expression(current);

        switch (current.kind()) {
            .attribute, .call, .subscript => current = current.child_first() orelse break,
            else => break,
        }
    }

    sink.report(current.span(), global_host_message);
}

fn python_runs_in_function(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..root.node_count()) |_| {
        const held = current.parent() orelse return false;

        switch (held.kind()) {
            .async_function_def, .function_def => if (current.kind() == .block) return true,
            .lambda => if (current.sibling_next() == null) return true,
            else => {},
        }

        current = held;
    }

    return false;
}

fn python_runs_in_module(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..root.node_count()) |_| {
        const held = current.parent() orelse return current.kind() == .module;

        switch (held.kind()) {
            .async_function_def,
            .class_def,
            .dict_comp,
            .function_def,
            .generator_exp,
            .lambda,
            .list_comp,
            .set_comp,
            => return false,
            else => {},
        }

        current = held;
    }

    return false;
}

fn python_host_of(context: *const Context, root: PythonView) PythonHost {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());

    var current = root;
    var unwrapped = false;

    for (0..alias_depth_max) |_| {
        current = peel_python_expression(current);

        switch (current.kind()) {
            .attribute => {
                if (unwrapped) return .none;

                const member = python_member_of(context, current) orelse return .none;
                if (!std.mem.eql(u8, member, dunder_dictionary_name)) return .none;

                unwrapped = true;
                current = current.child_first() orelse return .none;
            },
            .call => {
                if (unwrapped) return .none;
                if (python_calls_namespace(context, current)) return .namespace;

                unwrapped = true;
                current = python_namespace_argument(context, current) orelse return .none;
            },
            .name_node => switch (python_name_step(context, current)) {
                .alias => |value| current = value,
                .builtins_either => return if (unwrapped) .namespace else .either,
                .builtins_module => return if (unwrapped) .namespace else .module,
                .none => return .none,
            },
            .subscript => {
                if (!python_subscript_is_this_module(context, current)) return .none;
                return if (unwrapped) .namespace else .module;
            },
            else => return .none,
        }
    }

    return .none;
}

fn python_calls_namespace(context: *const Context, call_node: PythonView) bool {
    assert(context.front.language == .python);
    assert(call_node.kind() == .call);

    if (call_node.children().count() != 1) return false;

    const callee = peel_python_expression(call_node.child_first().?);
    const name = python_builtin_named(context, callee) orelse return false;
    if (std.mem.eql(u8, name, globals_name)) return true;
    if (!scan.word_in(&local_namespace_names, name)) return false;
    return python_runs_in_module(call_node);
}

fn python_namespace_argument(context: *const Context, call_node: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(call_node.kind() == .call);

    if (call_node.children().count() != 2) return null;

    const callee = peel_python_expression(call_node.child_first().?);
    const name = python_builtin_named(context, callee) orelse return null;
    if (!std.mem.eql(u8, name, namespace_function)) return null;

    const call = call_node.as_call() orelse return null;
    var arguments = call.arguments();

    return arguments.next();
}

fn python_builtin_named(context: *const Context, callee: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(callee.node < callee.node_count());

    switch (callee.kind()) {
        .attribute => {
            const owner = peel_python_expression(callee.child_first() orelse return null);
            if (owner.kind() != .name_node) return null;

            return switch (python_name_step(context, owner)) {
                .builtins_either, .builtins_module => python_member_of(context, callee),
                .alias, .none => null,
            };
        },
        .name_node => {
            const text = callee.text(context.source);

            const semantic = switch (context.front.bindings()) {
                .python => |held| held,
                else => return text,
            };

            const reference = semantic.reference_bound_named(callee.span()) orelse return text;
            const bound = semantic.reference_at(reference).resolution.bound;
            if (semantic.at(bound).kind != .import_from) return null;

            const fact = context.named_import_of(bound) orelse return null;
            const specifier = context.span_text(fact.specifier);
            if (!std.mem.eql(u8, specifier, builtins_module_name)) return null;
            return context.span_text(fact.remote);
        },
        else => return null,
    }
}

fn python_member_of(context: *const Context, attribute: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(attribute.kind() == .attribute);

    const position = attribute.token_first(.identifier) orelse return null;
    const member = context.text(attribute.token_at(position));

    assert(member.len > 0);

    return member;
}

fn python_name_step(context: *const Context, name_node: PythonView) PythonNameStep {
    assert(context.front.language == .python);
    assert(name_node.kind() == .name_node);

    const text = name_node.text(context.source);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return python_builtins_step(text),
    };

    const reference = semantic.reference_bound_named(name_node.span()) orelse {
        return python_builtins_step(text);
    };

    const bound = semantic.reference_at(reference).resolution.bound;
    const binding = semantic.at(bound);

    if (binding.kind == .import) {
        const fact = context.named_import_of(bound) orelse return .none;
        const specifier = context.span_text(fact.specifier);
        return if (std.mem.eql(u8, specifier, builtins_module_name)) .builtins_module else .none;
    }

    const value = python_alias_value(context, semantic, name_node, bound) orelse return .none;

    return .{ .alias = value };
}

fn python_builtins_step(text: []const u8) PythonNameStep {
    assert(text.len > 0);
    assert(builtins_module_name.len < builtins_dunder_name.len);

    if (std.mem.eql(u8, text, builtins_dunder_name)) return .builtins_either;
    if (std.mem.eql(u8, text, builtins_module_name)) return .builtins_module;
    return .none;
}

fn python_alias_value(
    context: *const Context,
    semantic: *const PythonSemantic,
    name_node: PythonView,
    bound: u32,
) ?PythonView {
    assert(context.front.language == .python);
    assert(bound < semantic.binding_slice().len);

    const binding = semantic.at(bound);

    const value = switch (binding.kind) {
        .assignment => python_assigned_value(context, binding.node) orelse return null,
        .named => walrus_value_of(context, binding.node) orelse return null,
        else => return null,
    };

    if (value.index() == name_node.index()) return null;

    switch (peel_python_expression(value).kind()) {
        .attribute, .call, .name_node, .subscript => {},
        else => return null,
    }

    const unique = python_binding_is_unique_in_scope(context, semantic, &.{
        .name = binding.name,
        .scope = binding.scope,
    });

    return if (unique) value else null;
}

fn python_assigned_value(context: *const Context, node: u32) ?PythonView {
    assert(context.front.language == .python);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (node >= context.front.node_count()) return null;

    const assigned = context.view(node).declaring_of();
    const assign = assigned.python.as_assign() orelse return null;

    return assign.value();
}

fn python_binding_is_unique_in_scope(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct { name: Span, scope: u32 },
) bool {
    assert(options.name.length > 0);
    assert(options.scope < semantic.scope_count());

    var named = naming.no_alias.named_in_scope(context, options.scope, options.name);
    var count: u32 = 0;

    for (0..semantic.count()) |_| {
        const index = named.next() orelse break;
        if (semantic.at(index).kind == .annotation) continue;

        count += 1;

        if (count > 1) return false;
    }

    return count == 1;
}

fn python_subscript_is_this_module(context: *const Context, subscript: PythonView) bool {
    assert(context.front.language == .python);
    assert(subscript.kind() == .subscript);

    const object = subscript.child_first() orelse return false;
    const key = peel_python_expression(subscript.child_at(1) orelse return false);
    if (key.kind() != .name_node) return false;
    if (!std.mem.eql(u8, key.text(context.source), dunder_name_word)) return false;
    return python_is_sys_modules(context, object);
}

fn python_is_sys_modules(context: *const Context, root: PythonView) bool {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());

    var current = root;
    var unwrapped = false;

    for (0..alias_depth_max) |_| {
        current = peel_python_expression(current);

        switch (current.kind()) {
            .attribute => {
                if (unwrapped) return false;

                const member = python_member_of(context, current) orelse return false;
                if (!std.mem.eql(u8, member, modules_name)) return false;

                unwrapped = true;
                current = current.child_first() orelse return false;
            },
            .name_node => switch (python_sys_step(context, current)) {
                .alias => |value| current = value,
                .none => return false,
                .sys_module => return unwrapped,
                .sys_modules => return !unwrapped,
            },
            else => return false,
        }
    }

    return false;
}

fn python_sys_step(context: *const Context, name_node: PythonView) PythonSysStep {
    assert(context.front.language == .python);
    assert(name_node.kind() == .name_node);

    const text = name_node.text(context.source);
    const named: PythonSysStep = if (std.mem.eql(u8, text, sys_module_name)) .sys_module else .none;

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return named,
    };

    const reference = semantic.reference_bound_named(name_node.span()) orelse return named;
    const bound = semantic.reference_at(reference).resolution.bound;

    switch (semantic.at(bound).kind) {
        .import => {
            const fact = context.named_import_of(bound) orelse return .none;
            const specifier = context.span_text(fact.specifier);
            return if (std.mem.eql(u8, specifier, sys_module_name)) .sys_module else .none;
        },
        .import_from => {
            const fact = context.named_import_of(bound) orelse return .none;
            const specifier = context.span_text(fact.specifier);
            if (!std.mem.eql(u8, specifier, sys_module_name)) return .none;

            const remote = context.span_text(fact.remote);
            return if (std.mem.eql(u8, remote, modules_name)) .sys_modules else .none;
        },
        else => {
            const value = python_alias_value(context, semantic, name_node, bound) orelse {
                return .none;
            };

            return .{ .alias = value };
        },
    }
}

fn peel_python_expression(root: PythonView) PythonView {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..paren_peel_max) |_| {
        switch (current.kind()) {
            .named_expr => current = current.child_at(1) orelse break,
            .parenthesized => current = current.child_first() orelse break,
            else => break,
        }
    }

    return current;
}

fn walrus_value_of(context: *const Context, node: u32) ?PythonView {
    assert(context.front.language == .python);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (node >= context.front.node_count()) return null;

    const held = context.view(node).python;
    const named = if (held.kind() == .named_expr) held else held.parent() orelse return null;
    if (named.kind() != .named_expr) return null;

    return named.child_at(1);
}

fn is_store_or_delete_target(node: PythonView) bool {
    assert(node.node < node.node_count());
    assert(node.kind().is_node());

    var current = node;

    for (0..target_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .list, .parenthesized, .starred, .tuple => {
                current = parent;

                continue;
            },
            .assign => return current.sibling_next() != null,
            .async_for, .aug_assign, .comprehension, .@"for" => {
                const first = parent.child_first() orelse return false;
                return first.index() == current.index();
            },
            .ann_assign => {
                const first = parent.child_first() orelse return false;
                if (first.index() != current.index()) return false;

                const assign = parent.as_assign() orelse return false;
                return assign.value() != null;
            },
            .delete => return true,
            .with_item => {
                const target = parent.child_at(1) orelse return false;
                return target.index() == current.index();
            },
            else => return false,
        }
    }

    return false;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a nonlocal rebinds the enclosing function's local and is quiet" {
    const source = "def test_run():\n    count = 0\n\n    def bump():\n        nonlocal " ++
        "count\n        count += 1\n\n    async def after(response):\n        nonlocal " ++
        "count\n        count = 2\n        return response\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a global inside a test's closure is still reported" {
    const source = "count = 0\n\ndef test_run():\n    def bump():\n        global count\n" ++
        "        count += 1\n";

    try expect_count(.python, source, 1);
}

test "an assignment through a global host is reported" {
    const source = "function run() {\n    globalThis.count = 1;\n    window.held += 2;\n    " ++
        "self.count = 3;\n}\n";

    try expect_count(.javascript, source, 2);
}

test "a host assignment at module level is not a rebinding" {
    try testing.expect_quiet(@This(), .typescript, "globalThis.count = 1;\n");
}

test "a global statement is reported" {
    try expect_count(.python, "def f():\n    global counter\n    counter = 1\n", 1);
}

test "a host passed in as a parameter still writes global state" {
    const source = "(function (global, factory) {\n    factory(global);\n})(this, function " ++
        "(window, noGlobal) {\n    var _$ = window.$;\n\n    jQuery.noConflict = function " ++
        "(deep) {\n        if (window.$ === jQuery) {\n            window.$ = _$;\n        }\n" ++
        "\n        return jQuery;\n    };\n\n    if (!noGlobal) {\n        window.jQuery = " ++
        "window.$ = jQuery;\n    }\n});\n";

    try expect_count(.javascript, source, 3);
}

test "a python function that rebinds module state through globals or sys.modules is reported" {
    const source = "import sys\n\n\ndef f(v):\n    globals()[\"t\"] = v\n" ++
        "    globals()[\"u\"] += v\n    del globals()[\"w\"]\n    globals().update(t=v)\n" ++
        "    setattr(sys.modules[__name__], \"t\", v)\n" ++
        "    delattr(sys.modules[__name__], \"t\")\n    sys.modules[__name__].t = v\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 5, 5 },
        .{ 6, 5 },
        .{ 7, 9 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 5 },
    });
}

test "a python read of globals or a module level write is quiet" {
    const source = "import sys\n\nglobals()[\"t\"] = 1\n\n\ndef f():\n" ++
        "    value = globals()[\"t\"]\n    names = globals().keys()\n" ++
        "    setattr(other, \"t\", value)\n    return sys.modules[__name__].t, names\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python globals method that needs arguments to change anything is quiet without them" {
    const source = "def f():\n    globals().update()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python globals method that changes it without arguments is reported" {
    const source = "def f():\n    globals().clear()\n    globals().popitem()\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 2, 5 },
        .{ 3, 5 },
    });
}

test "a python store through globals in a tuple or loop or del on module is reported" {
    const source = "import sys\n\n\ndef f(value, rows):\n" ++
        "    globals()[\"total\"], count = value, 1\n" ++
        "    for globals()[\"total\"] in rows:\n        pass\n" ++
        "    globals()[\"total\"]: int = value\n" ++
        "    del sys.modules[__name__].total\n" ++
        "    return count\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 5, 5 },
        .{ 6, 9 },
        .{ 8, 5 },
        .{ 9, 9 },
    });
}

test "a python bare annotation on globals or reading it on the right side is quiet" {
    const source = "import sys\n\n\ndef f(rows):\n    globals()[\"total\"]: int\n" ++
        "    for item in globals()[\"rows\"]:\n        pass\n" ++
        "    first, second = globals()[\"total\"], sys.modules[__name__].total\n" ++
        "    return first, second, item\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python global statement reports whether the scope rebinds or only reads it" {
    const read_only = "count = 0\n\n\ndef read():\n    global count\n    return count\n";
    const module_level = "global count\ncount = 0\n";
    const class_read = "count = 0\n\n\nclass Box:\n    global count\n    held = count\n";
    const class_write = "count = 0\n\n\nclass Box:\n    global count\n    count = 1\n";
    const function_write = "count = 0\n\n\ndef bump():\n    global count\n    count = 1\n";

    try testing.expect_findings(@This(), .python, read_only, &.{unused_global_message});
    try testing.expect_findings(@This(), .python, module_level, &.{module_global_message});
    try testing.expect_findings(@This(), .python, class_read, &.{unused_global_message});
    try testing.expect_findings(@This(), .python, class_write, &.{class_rebind_message});
    try testing.expect_findings(@This(), .python, function_write, &.{function_rebind_message});
}

test "a python renamed sys or modules import rebinding module state is reported" {
    const reported = "import sys as system\nimport sys as _sys\n" ++
        "from sys import modules as loaded\n\n\n" ++
        "def f(value):\n" ++
        "    system.modules[__name__].t = value\n" ++
        "    _sys.modules[__name__].t = value\n" ++
        "    setattr(_sys.modules[__name__], \"t\", value)\n" ++
        "    delattr(_sys.modules[__name__], \"t\")\n" ++
        "    loaded[__name__].t = value\n" ++
        "    setattr(loaded[__name__], \"t\", value)\n" ++
        "    del loaded[__name__].t\n" ++
        "    mods = _sys.modules\n" ++
        "    mods[__name__].t = value\n";

    const quiet = "import other as system\nimport other as sys\n" ++
        "from other import modules as loaded\n\n\n" ++
        "def f(value):\n" ++
        "    system.modules[__name__].t = value\n" ++
        "    sys.modules[__name__].t = value\n" ++
        "    setattr(sys.modules[__name__], \"t\", value)\n" ++
        "    loaded[__name__].t = value\n" ++
        "    return loaded[__name__].t\n";

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 9 },
        .{ 15, 5 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript host stores inside arrow functions, static blocks and field initializers report" {
    const source =
        \\const a = () => { window.x = 1; };
        \\run(() => { globalThis.y = 2; });
        \\const b = () => (window.z = 3);
        \\const c = () => global.w = 4;
        \\class Box {
        \\    static {
        \\        window.init = 1;
        \\    }
        \\    x = (globalThis.field = 2);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 1, 19 },
        .{ 2, 13 },
        .{ 3, 18 },
        .{ 4, 17 },
        .{ 7, 9 },
        .{ 9, 10 },
    });
}

test "javascript host stores via brackets, casts, updates, patterns, loops and logical assign" {
    const source_javascript =
        \\function f(o, pair, xs) {
        \\    window["x"] = 1;
        \\    (window).y = 2;
        \\    window.count++;
        \\    --globalThis.count;
        \\    [window.a, window.b] = pair;
        \\    ({ x: globalThis.y } = o);
        \\    for (window.k in o) {}
        \\    for (globalThis.v of xs) {}
        \\    window./* c */z = 3;
        \\    window.a ||= 1;
        \\    window.b &&= 2;
        \\    window.c >>>= 1;
        \\}
        \\
    ;

    const source_typescript =
        \\function f() {
        \\    (window as any).x = 1;
        \\    (<any>window).y = 2;
        \\    window!.z = 3;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source_javascript, &.{
        .{ 2, 5 },
        .{ 3, 6 },
        .{ 4, 5 },
        .{ 5, 7 },
        .{ 6, 6 },
        .{ 6, 16 },
        .{ 7, 11 },
        .{ 8, 10 },
        .{ 9, 10 },
        .{ 10, 5 },
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 5 },
    });
    try testing.expect_anchors(@This(), .typescript, source_typescript, &.{
        .{ 2, 6 },
        .{ 3, 11 },
        .{ 4, 5 },
    });
}

test "javascript member hosts, typeof queries and local host shadows stay quiet" {
    const source_javascript =
        \\function f(dom, jestEnv) {
        \\    dom.window.x = 1;
        \\    jestEnv.global.legacy = true;
        \\    const window = {};
        \\    window.x = 2;
        \\}
        \\function g() {
        \\    let global = {};
        \\    global.x = 1;
        \\}
        \\
    ;

    const source_typescript =
        \\export function f(fetchFn: typeof globalThis.fetch = globalThis.fetch) {
        \\    let x: typeof globalThis.fetch = fetchFn;
        \\    return x;
        \\}
        \\class A {
        \\    constructor(private t: typeof window.setTimeout = window.setTimeout) {}
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, source_javascript);
    try testing.expect_quiet(@This(), .typescript, source_typescript);
}

test "javascript delete, defineProperty, assign, Reflect and implicit globals report" {
    const reported =
        \\function f() {
        \\    delete window.x;
        \\    Object.defineProperty(window, "x", { value: 1 });
        \\    Object.assign(globalThis, { x: 1 });
        \\    Reflect.set(globalThis, "x", 1);
        \\    Reflect.deleteProperty(global, "x");
        \\    undeclared = 1;
        \\}
        \\
    ;

    const quiet =
        \\let declared = 0;
        \\function f(obj) {
        \\    declared = 1;
        \\    Object.assign(globalThis);
        \\    with (obj) {
        \\        maybeProp = 1;
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 12 },
        .{ 3, 27 },
        .{ 4, 19 },
        .{ 5, 17 },
        .{ 6, 28 },
        .{ 7, 5 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript catch host shadows stay quiet while declare global stores report" {
    const js_catch =
        \\function f() {
        \\    try { g(); } catch (window) { window.x = 1; }
        \\}
        \\function h() {
        \\    try { g(); } catch ({ window }) { window.y = 1; }
        \\}
        \\function k() {
        \\    try { g(); } catch ([globalThis]) { globalThis.z = 1; }
        \\}
        \\
    ;

    const ts_ambient =
        \\declare global {
        \\    var __TEST__: boolean;
        \\    let __LET__: number;
        \\    const __CONST__: number;
        \\    function __FN__(): void;
        \\    class __CLS__ {}
        \\}
        \\export declare global {
        \\    var __EXPORTED__: boolean;
        \\}
        \\declare var __DEV__: boolean;
        \\export function f() {
        \\    __TEST__ = false;
        \\    __LET__++;
        \\    __EXPORTED__ = true;
        \\    __DEV__ = true;
        \\    delete __DEV__;
        \\}
        \\
    ;

    const ts_ambient_quiet =
        \\declare var __READ__: boolean;
        \\declare global {
        \\    var __SHADOWED__: number;
        \\}
        \\export function f() {
        \\    let __SHADOWED__ = 0;
        \\    __SHADOWED__ = 1;
        \\    return __READ__ ? __SHADOWED__ : 0;
        \\}
        \\
    ;

    const ts_reported =
        \\declare global {
        \\    interface OnlyType { a: number; }
        \\}
        \\declare module "other" {
        \\    var __OTHER__: number;
        \\}
        \\export function f() {
        \\    __UNDECLARED__ = 1;
        \\    OnlyType = 2;
        \\    __OTHER__ = 3;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, js_catch);
    try testing.expect_anchors(@This(), .typescript, ts_ambient, &.{
        .{ 13, 5 },
        .{ 14, 5 },
        .{ 15, 5 },
        .{ 16, 5 },
        .{ 17, 12 },
    });
    try testing.expect_quiet(@This(), .typescript, ts_ambient_quiet);
    try testing.expect_anchors(@This(), .typescript, ts_reported, &.{
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
    });
}

test "javascript host alias and host chain stores report while let alias stays quiet" {
    const reported =
        \\function f() {
        \\    const g = globalThis;
        \\    const w = window;
        \\    g.counter = 1;
        \\    w.counter = 2;
        \\    globalThis.window.counter = 3;
        \\    window.self.counter = 4;
        \\    window.window.counter = 5;
        \\    Object.assign(g, { x: 1 });
        \\    delete w.counter;
        \\}
        \\
    ;

    const quiet =
        \\function f(dom) {
        \\    let g = globalThis;
        \\    g = {};
        \\    g.counter = 1;
        \\    dom.window.x = 1;
        \\    self.counter = 2;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 4, 5 },
        .{ 5, 5 },
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 19 },
        .{ 10, 12 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "python stores through globals and sys.modules aliases report when uniquely bound" {
    const reported =
        \\import sys
        \\
        \\
        \\def f(k, v):
        \\    g = globals()
        \\    g[k] = v
        \\    g[k] += 1
        \\    del g[k]
        \\    g.update(t=v)
        \\    module = sys.modules[__name__]
        \\    module.total = 1
        \\    setattr(module, "total", 1)
        \\    delattr(module, "total")
        \\    del module.total
        \\
    ;

    const quiet =
        \\import sys
        \\
        \\
        \\def f(k, v):
        \\    g = globals()
        \\    g = {}
        \\    g[k] = v
        \\    module = sys.modules[__name__]
        \\    module = object()
        \\    module.total = 1
        \\    return g[k], module.total
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 9 },
        .{ 9, 5 },
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 14, 9 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "python stores into builtins or __builtins__ report while shadows stay quiet" {
    const reported =
        \\import builtins
        \\import builtins as b
        \\
        \\
        \\def f(value):
        \\    builtins.total = 1
        \\    builtins._ = value
        \\    builtins.total += 1
        \\    setattr(builtins, "total", 1)
        \\    delattr(builtins, "total")
        \\    del builtins.total
        \\    b.other = 2
        \\    setattr(b, "other", 2)
        \\    __builtins__.x = 1
        \\    __builtins__["y"] = 2
        \\
    ;

    const quiet =
        \\import other as b
        \\
        \\
        \\def f(builtins):
        \\    builtins.total = 1
        \\    b.other = 2
        \\    return builtins.total
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 9 },
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 14, 5 },
        .{ 15, 5 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "TIGER-1654 python parameter default after builtins annotation is not a store" {
    const source =
        \\import builtins
        \\import sys
        \\
        \\
        \\def make(text: builtins.str = "x", item: sys.modules[__name__].Thing = None) -> None:
        \\    print(text, item)
        \\
        \\
        \\def store(value):
        \\    builtins.input = value
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{.{ 10, 5 }});
}

test "a lambda rebinds module state wherever it is written" {
    const reported =
        \\import builtins
        \\import sys
        \\
        \\HOOK = lambda value: setattr(builtins, "hook", value)
        \\BOTH = [lambda value: globals().update(total=value), None]
        \\
        \\
        \\class Registry:
        \\    on_add = lambda self, value: globals().__setitem__("total", value)
        \\
        \\    def bind(self):
        \\        self.on_drop = lambda: delattr(sys.modules[__name__], "total")
        \\
        \\
        \\def outer():
        \\    return lambda value: lambda: builtins.__dict__.update(total=value)
        \\
    ;

    const quiet =
        \\import builtins
        \\
        \\HELD = lambda value=setattr(builtins, "held", 1): value
        \\ROWS = [setattr(builtins, "row", item) for item in range(3)]
        \\READ = lambda: globals()["total"]
        \\
        \\
        \\@(lambda function: function)
        \\def decorated(value=setattr(builtins, "seen", 1)):
        \\    return value
        \\
        \\
        \\class Body:
        \\    setattr(builtins, "body", 1)
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 4, 22 },
        .{ 5, 23 },
        .{ 9, 34 },
        .{ 12, 32 },
        .{ 16, 34 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a parameter default runs in the scope that holds the function" {
    const reported =
        \\import builtins
        \\
        \\
        \\def outer():
        \\    def inner(value=setattr(builtins, "total", 1)):
        \\        return value
        \\
        \\    return lambda value=setattr(builtins, "other", 1): inner(value)
        \\
    ;

    const quiet =
        \\import builtins
        \\
        \\
        \\def held(value=setattr(builtins, "total", 1)):
        \\    return value
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{ .{ 5, 21 }, .{ 8, 25 } });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "parentheses around a host change nothing" {
    const reported =
        \\import builtins
        \\import sys
        \\
        \\
        \\def f(rows, value):
        \\    (globals())["total"] = value
        \\    (sys.modules[__name__]).total = value
        \\    ((builtins)).total = value
        \\    setattr((builtins), "total", value)
        \\    (globals()).update(total=value)
        \\    del (globals())["total"]
        \\    (builtins.total) = value
        \\    (sys).modules[(__name__)].total = value
        \\    for (globals()["total"]) in rows:
        \\        pass
        \\
    ;

    const quiet =
        \\def f(held, value):
        \\    (held)["total"] = value
        \\    (held.data).total = value
        \\    setattr((held), "total", value)
        \\    return (globals())["total"]
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 6, 6 },
        .{ 7, 6 },
        .{ 8, 7 },
        .{ 9, 5 },
        .{ 10, 6 },
        .{ 11, 10 },
        .{ 12, 6 },
        .{ 13, 6 },
        .{ 14, 10 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a store through a module's dict is the store its globals call is" {
    const reported =
        \\import builtins
        \\import sys
        \\
        \\
        \\def f(value):
        \\    sys.modules[__name__].__dict__["total"] = value
        \\    vars(sys.modules[__name__])["total"] = value
        \\    vars(builtins).update(total=value)
        \\    builtins.__dict__["total"] = value
        \\    del __builtins__.__dict__["total"]
        \\    sys.modules[__name__].__dict__.pop("total")
        \\    sys.modules[__name__].__setattr__("total", value)
        \\    builtins.__delattr__("total")
        \\    held = vars(builtins)
        \\    held["total"] = value
        \\
    ;

    const quiet =
        \\import builtins
        \\import sys
        \\
        \\
        \\def f(held, value):
        \\    vars(held)["total"] = value
        \\    held.__dict__["total"] = value
        \\    held.__setattr__("total", value)
        \\    vars()["total"] = value
        \\    locals()["total"] = value
        \\    sys.modules["held"].__dict__["total"] = value
        \\    copied = dict(vars(builtins))
        \\    copied["total"] = value
        \\    return sys.modules[__name__].__dict__["total"], vars(builtins).get("total")
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 9 },
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 15, 5 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "the locals of a module are its globals" {
    const reported =
        \\module_locals = locals()
        \\module_vars = vars()
        \\
        \\
        \\def f(value):
        \\    module_locals["total"] = value
        \\    module_vars.update(total=value)
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{ .{ 6, 5 }, .{ 7, 5 } });
}

test "a javascript name the module declares or imports is not the host" {
    const quiet = [_][]const u8{
        \\const window = Object.freeze({});
        \\function f() {
        \\    window.a = 1;
        \\    Object.assign(window, { b: 1 });
        \\}
        ,
        \\import { window } from "./w.js";
        \\function f() {
        \\    window.a = 1;
        \\}
        ,
        \\import { window } from "vscode";
        \\const f = () => Reflect.set(window, "a", 1);
        ,
        \\import globalThis from "./held.js";
        \\function f() {
        \\    delete globalThis.a;
        \\}
        ,
        \\import global from "./global.css";
        \\function f() {
        \\    global.a = 1;
        \\}
        ,
        \\import { create as window } from "./window.js";
        \\function f() {
        \\    window.a = 1;
        \\}
        ,
        \\const window = require("./held");
        \\function f() {
        \\    window.a = 1;
        \\}
        ,
        \\class window {}
        \\function f() {
        \\    window.a = 1;
        \\}
        ,
    };

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .javascript, source);
        try testing.expect_quiet(@This(), .typescript, source);
    }
}

test "a javascript module named after the host is the host" {
    const reported = [_][]const u8{
        \\import window from "global/window";
        \\function f() {
        \\    window.a = 1;
        \\}
        ,
        \\import { global } from "../util/global.js";
        \\function f() {
        \\    global.a = 1;
        \\}
        ,
        \\import { default as root } from "./globalThis/index.ts";
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\import * as window from "./window";
        \\function f() {
        \\    window.a = 1;
        \\}
        ,
        \\const root = require("../internals/global");
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
    };

    for (reported) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_anchors(@This(), .javascript, source, &.{.{ 3, 5 }});
        try testing.expect_anchors(@This(), .typescript, source, &.{.{ 3, 5 }});
    }
}

test "a javascript const reaches the host through each operand that can hold it" {
    const reported = [_][]const u8{
        \\const root = (typeof window !== "undefined" && window) || global;
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\const root = typeof global !== "undefined" ? global : {};
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\const root = options.root ?? globalThis;
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\const root = (0, globalThis);
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
    };

    const quiet = [_][]const u8{
        \\const root = window && {};
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\const root = window ? {} : [];
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\const root = (globalThis, {});
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
        \\const root = window.location || globalThis.document;
        \\function f() {
        \\    root.a = 1;
        \\}
        ,
    };

    for (reported) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_anchors(@This(), .javascript, source, &.{.{ 3, 5 }});
    }

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .javascript, source);
    }
}

fn is_unique_by_scan(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct { name: Span, scope: u32 },
) bool {
    assert(options.name.length > 0);
    assert(options.scope < semantic.scope_count());

    const mangled = context.mangled_text(options.name);
    var count: u32 = 0;

    for (semantic.binding_slice()) |binding| {
        if (binding.scope != options.scope) continue;
        if (binding.kind == .annotation) continue;
        if (std.mem.eql(u8, context.mangled_text(binding.name), mangled)) count += 1;
    }

    return count == 1;
}

test "a python name is unique in its scope when a scan of all bindings says so" {
    const source =
        \\size = 1
        \\count = 2
        \\count = 3
        \\kind: int
        \\kind = size
        \\late: int
        \\__size = 5
        \\class Held:
        \\    __size = 4
        \\    __count = 5
        \\    __count = 6
        \\    count = 7
        \\    def __run(self):
        \\        global __size, size, __other
        \\        __size = self
        \\        __other = self
        \\        size = self
        \\        __size = count
        \\class Other:
        \\    def __run(self):
        \\        global __size, __other
        \\        __size = 3
        \\        __other = 4
        \\def run(first):
        \\    second = first
        \\    for second in first:
        \\        third = second
        \\    third: int
        \\    return [first for first in second]
        \\
    ;

    var fixture: testing.Fixture = undefined;
    try fixture.init(.python, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const semantic = context.front.bindings().python;
    const asked_count = semantic.scope_count() * semantic.count();
    var unique_count: u32 = 0;

    for (0..semantic.scope_count()) |scope| {
        for (semantic.binding_slice()) |binding| {
            const name = binding.name;
            const expected = is_unique_by_scan(
                context,
                semantic,
                &.{ .name = name, .scope = @intCast(scope) },
            );

            const found = python_binding_is_unique_in_scope(
                context,
                semantic,
                &.{ .name = name, .scope = @intCast(scope) },
            );

            try std.testing.expectEqual(expected, found);

            unique_count += @intFromBool(found);
        }
    }

    try std.testing.expect(unique_count > 10);
    try std.testing.expect(unique_count < @divFloor(asked_count, 2));
}
