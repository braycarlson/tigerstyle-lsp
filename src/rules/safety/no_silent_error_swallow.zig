const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const rust_functions = @import("../rust_functions.zig");
const rust_io_methods = @import("rust_io_methods.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Category = scylla.View.Category;
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const NameLists = @import("../name_lists.zig");
const OdinView = scylla.odin.View;
const Rule = scylla.Rule;
const RustResolver = @import("../rust_resolver.zig");
const RustView = scylla.rust.View;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const Binding = struct {
    assign: u32,
    name: Span,
};

const BindingScan = struct {
    angle_depth: u32 = 0,
    depth: u32 = 0,
    expect_separator: bool = false,
    in_type: bool = false,
    index_depth: u32 = 0,
    index_last: u32 = 0,
    last: ?Span = null,
};

const CallQuery = struct {
    awaited: bool,
    call: View,
    is_bare: bool,
    node: View,
};

const CallTarget = struct {
    awaited: bool,
    call: View,
};

const Calls = struct {
    context: *const Context,
    rust_resolver: RustResolver,
};

const Closure = struct {
    body: u32,
    end: u32,
    first: u32,
};

const Capture = struct {
    head: u32,
    name: ?[]const u8,
};

const LiteralClose = struct {
    index: u32,
    requires_semicolon: bool,
};

const Operand = struct {
    end: u32,
    start: u32,
};

const WrappedLiteral = struct {
    close: LiteralClose,
    value: u32,
};

const SilentBlock = struct {
    end: u32,
    falls_through: bool,
};

const SilentProng = struct {
    end: u32,
    falls_through: bool,
    start: u32,
};

const SwitchInBlock = struct {
    block_end: u32,
    switched: u32,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"All errors must be handled. An analysis of production failures in " ++
                "distributed data-intensive systems found that the majority of catastrophic " ++
                "failures could have been prevented by simple testing of error handling code.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 7: \"The return value of non-void functions must be checked " ++
                "by each calling function [...].\"",
        },
    },
    .code = "TS028",
    .default_on = true,
    .description = "An error is handled, propagated, or crashed on by name, never dropped.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-silent-error-swallow",
    .severity = .@"error",
    .summary = "An error must be handled, not silently discarded",
    .url = "",
};

const absence_methods = [_][]const u8{ "ok_or", "ok_or_else" };
const arm_arrow = "=>";
const as_builtin = "@as";
const binding_categories = [_]Category{ .declaration, .assignment };
const binding_scan_max: u32 = 2_048;
const binding_word = "let";
const bound_names_max: u32 = 128;
const call_start_steps_max: u32 = 256;
const capture_bar = "|";
const capture_discard_max: u32 = 4;
const capture_scan_max: u32 = 4;
const catch_word = "catch";
const closure_bars = "||";
const crash_macros = [_][]const u8{ "panic", "todo", "unimplemented", "unreachable" };
const defer_words = [_][]const u8{ "defer", "errdefer", "go" };
const deferral_markers = [_][]const u8{ "FIXME", "TODO" };
const directive_markers = @import("../directives.zig").words;
const discard_depth_max: u32 = 8;
const discard_name = "_";
const dropping_categories = [_]Category{ .expression, .call };
const else_word = "else";
const error_name = "err";
const error_variant = "Err";
const explanation_lines_max: u32 = 32;
const explanation_words = [_][]const u8{ "error", "ignore", "ignoring" };
const fallback_words = [_][]const u8{ "false", "nil", "null", "true", "undefined" };
const handler_names = [_][]const u8{ "catch", "then" };
const if_word = "if";
const literal_depth_max: u32 = 8;
const nil_words = [_][]const u8{ ".None", "nil" };
const noop_name = "noop";
const operand_scan_max: u32 = 64;
const or_else_word = "or_else";
const pattern_scan_max: u32 = 64;
const prefix_operators = [_][]const u8{ "!", "&", "+", "-", "~" };
const return_qualifiers = [_][]const u8{ "addrspace", "align", "allowzero", "const", "volatile" };
const swallow_depth_max: u32 = 32;
const swallow_steps_max: u32 = 128;
const then_name = "then";

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (is_script(context.front.language)) {
        javascript_run(context, sink);

        return;
    }

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.is_keyword(.except)) {
            handler_report(context, sink, index);
            catch_fallback_report(context, sink, index);
            error_switch_report(context, sink, index);
        }

        if (token.is_keyword(.branch_else)) {
            if (captures(context, index + 1)) {
                handler_report(context, sink, index);
                else_fallback_report(context, sink, index);
                error_switch_report(context, sink, index);
            }
        }

        if (token.kind == .identifier) {
            callback_report(context, sink, index);
            error_arm_report(context, sink, index);
        }

        if (token.is_keyword(.other)) fallback_report(context, sink, index);
    }

    calls_run(context, sink);
    empty_error_branch(context, sink);
}

fn calls_run(context: *const Context, sink: *Sink) void {
    assert(!is_script(context.front.language));

    var calls: Calls = .{ .context = context, .rust_resolver = .{ .context = context } };

    for (binding_categories) |category| {
        for (context.front.nodes_of(category)) |position| {
            discard_report(&calls, sink, context.view(position));
        }
    }

    for (dropping_categories) |category| {
        for (context.front.nodes_of(category)) |position| {
            const node = context.view(position);

            dropped_report(context, sink, node);
            drop_report(&calls, sink, node);
        }
    }

    for (context.front.nodes_of(.call)) |position| {
        const node = context.view(position);

        assert(node.category() == .call);

        bare_report(&calls, sink, node);
        default_report(&calls, sink, node);
    }
}

fn is_script(language: Language) bool {
    const script = language == .javascript or language == .typescript;

    if (language == .javascript) assert(script);
    if (language == .python) assert(!script);

    return script;
}

fn javascript_run(context: *const Context, sink: *Sink) void {
    assert(is_script(context.front.language));

    for (context.front.nodes_of(.except)) |position| {
        const view = context.view(position);

        assert(view == .javascript);

        javascript_catch_report(context, sink, view.javascript);
    }

    for (context.front.nodes_of(.declaration)) |position| {
        const view = context.view(position);

        assert(view == .javascript);

        javascript_discard_report(context, sink, view.javascript);
    }

    for (context.front.nodes_of(.call)) |position| {
        const node = context.view(position);

        assert(node == .javascript);
        assert(node.category() == .call);

        javascript_callback_report(context, sink, node);
        javascript_bare_report(context, sink, node);
    }
}

fn javascript_catch_report(context: *const Context, sink: *Sink, clause: JsView) void {
    assert(is_script(context.front.language));
    assert(clause.kind() == .catch_clause);

    const block = clause.child_first_of(.statement_block) orelse return;
    const ignored = javascript_catch_binding_name(context, clause);

    if (!javascript_block_drops_error(context, block, &.{
        .allow_jumps = true,
        .ignored = ignored,
    })) return;

    const keyword = clause.token_first(.catch_keyword) orelse return;
    const token = clause.token_at(keyword);
    const line = context.line_of(token.offset);
    if (javascript_explained_above_line(context, line)) return;

    sink.report(token.span(), "the handler drops the error it caught");
}

fn javascript_catch_binding_name(context: *const Context, clause: JsView) ?[]const u8 {
    assert(clause.kind() == .catch_clause);
    assert(clause.index() < clause.node_count());

    const first = clause.child_first() orelse return null;
    if (first.kind() != .identifier_node) return null;

    const name = first.text(context.source);
    return if (name.len > 0) name else null;
}

fn javascript_callback_report(context: *const Context, sink: *Sink, node: View) void {
    assert(is_script(context.front.language));
    assert(node.category() == .call);

    const js_call = node.javascript;
    if (js_call.kind() != .call_expression) return;

    const call = js_call.as_call() orelse return;
    const callee = call.callee() orelse return;
    if (callee.kind() != .member_expression) return;

    const member = callee.as_member() orelse return;
    const property = member.property() orelse return;
    const name = property.text(context.source);
    if (!scan.word_in(&handler_names, name)) return;

    var arguments = call.arguments();
    if (std.mem.eql(u8, name, then_name)) _ = arguments.next() orelse return;

    const raw_callback = arguments.next() orelse return;
    const callback = javascript_unwrap_expression(raw_callback);
    if (!javascript_callback_drops_error(context, callback)) return;

    if (javascript_statement_explained(context, js_call)) return;

    const property_span = property.span();
    const call_end = js_call.span().end();

    assert(call_end > property_span.offset);

    sink.report(
        .{ .offset = property_span.offset, .length = call_end - property_span.offset },
        "the handler drops the error it caught",
    );
}

fn javascript_callback_drops_error(context: *const Context, callback: JsView) bool {
    assert(is_script(context.front.language));
    assert(callback.index() < callback.node_count());

    return switch (callback.kind()) {
        .arrow_function, .function_expression, .generator_function => {
            return javascript_function_drops_error(context, callback);
        },
        .identifier_node => javascript_identifier_callback_drops_error(context, callback),
        .member_expression => javascript_member_callback_drops_error(context, callback),
        else => false,
    };
}

fn javascript_identifier_callback_drops_error(context: *const Context, ident: JsView) bool {
    assert(is_script(context.front.language));
    assert(ident.kind() == .identifier_node);

    const bindings = context.front.bindings();
    var bound = javascript_binding_at(context, ident.span()) orelse return false;

    for (0..literal_depth_max) |_| {
        const binding = bindings.at(bound);

        if (binding.class == .import) {
            return javascript_import_is_noop(context, bound, binding.name.text(context.source));
        }

        switch (binding.class) {
            .constant, .function => {},
            .local => {
                if (javascript_binding_is_reassigned(context, bound)) return false;
            },
            else => return false,
        }

        if (binding.node >= context.front.node_count()) return false;

        const declaring = context.view(binding.node).declaring_of().javascript;
        if (javascript_function_of_declaration(declaring)) |function_view| {
            return javascript_function_drops_error(context, function_view);
        }

        const declarator = javascript_declarator_around(declaring) orelse return false;
        const raw = declarator.value() orelse return false;
        const value = javascript_unwrap_expression(raw);

        if (javascript_loads_a_module(context, value)) {
            return javascript_required_noop(context, declarator, binding.name);
        }

        const target = declarator.target() orelse return false;
        if (target.kind() != .identifier_node) return false;

        if (value.kind() == .member_expression) {
            return javascript_member_callback_drops_error(context, value);
        }

        if (value.kind() != .identifier_node) return false;

        const next = javascript_binding_at(context, value.span()) orelse return false;
        if (next == bound) return false;

        bound = next;
    }

    return false;
}

fn javascript_declarator_around(node: JsView) ?scylla.javascript.Declarator {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..literal_depth_max) |_| {
        switch (current.kind()) {
            .variable_declarator => return current.as_declarator(),
            .identifier_node,
            .object_assignment_pattern,
            .object_pattern,
            .pair_pattern,
            .shorthand_property_identifier_pattern,
            => current = current.parent() orelse return null,
            else => return null,
        }
    }

    return null;
}

fn javascript_required_noop(
    context: *const Context,
    declarator: scylla.javascript.Declarator,
    local: Span,
) bool {
    assert(is_script(context.front.language));
    assert(local.end() <= context.source.len);

    if (std.ascii.eqlIgnoreCase(context.span_text(local), noop_name)) return true;

    const target = declarator.target() orelse return false;
    if (target.kind() != .object_pattern) return false;

    var pairs = target.children_of(.pair_pattern);

    for (0..target.node_count()) |_| {
        const pair = pairs.next() orelse return false;
        const key = pair.child_first() orelse continue;
        const value = pair.children().last() orelse continue;
        if (value.span().offset != local.offset) continue;
        return std.ascii.eqlIgnoreCase(key.text(context.source), noop_name);
    }

    return false;
}

fn javascript_binds_a_module(context: *const Context, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(is_script(context.front.language));
    assert(bound < bindings.count());

    const binding = bindings.at(bound);

    switch (binding.class) {
        .import => return true,
        .constant => {},
        .local => if (javascript_binding_is_reassigned(context, bound)) return false,
        else => return false,
    }

    if (binding.node >= context.front.node_count()) return false;

    const declaring = context.view(binding.node).declaring_of().javascript;
    const declarator = declaring.as_declarator() orelse return false;
    const target = declarator.target() orelse return false;
    if (target.kind() != .identifier_node) return false;

    const value = declarator.value() orelse return false;
    return javascript_loads_a_module(context, javascript_unwrap_expression(value));
}

fn javascript_loads_a_module(context: *const Context, value: JsView) bool {
    assert(is_script(context.front.language));
    assert(value.index() < value.node_count());

    var held = value;

    if (held.kind() == .await_expression) {
        const awaited = held.child_first() orelse return false;

        held = javascript_unwrap_expression(awaited);
    }

    if (held.kind() != .call_expression) return false;

    const call = held.as_call() orelse return false;
    const callee = call.callee() orelse return held.holds(.import_keyword);
    const spelled = callee.text(context.source);
    if (std.mem.eql(u8, spelled, "import")) return true;
    if (!std.mem.eql(u8, spelled, "require")) return false;
    return javascript_binding_at(context, callee.span()) == null;
}

fn javascript_import_is_noop(context: *const Context, bound: u32, local_name: []const u8) bool {
    assert(bound < context.front.bindings().count());
    assert(is_script(context.front.language));
    assert(local_name.len > 0);

    if (std.ascii.eqlIgnoreCase(local_name, noop_name)) return true;

    var facts = context.facts_of(bound);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return false;
        const remote = fact.remote_span() orelse continue;
        if (std.ascii.eqlIgnoreCase(context.span_text(remote), noop_name)) return true;
    }

    return false;
}

fn javascript_binding_is_reassigned(context: *const Context, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(is_script(context.front.language));
    assert(bound < bindings.count());

    const declared = bindings.at(bound).name.offset;

    for (context.writes().of(bound)) |write| {
        if (context.view(write.node).span().offset != declared) return true;
    }

    return false;
}

fn javascript_member_callback_drops_error(context: *const Context, member_view: JsView) bool {
    assert(is_script(context.front.language));
    assert(member_view.kind() == .member_expression);

    const member = member_view.as_member() orelse return false;
    const object = member.object() orelse return false;
    const property = member.property() orelse return false;
    const property_name = property.text(context.source);
    if (property_name.len == 0) return false;

    if (object.kind() == .identifier_node) {
        const object_name = object.text(context.source);
        const bound = javascript_binding_at(context, object.span());

        if (bound == null) {
            if (std.mem.eql(u8, object_name, "Function")) {
                return std.mem.eql(u8, property_name, "prototype");
            }
        }

        if (std.ascii.eqlIgnoreCase(property_name, noop_name)) {
            if (bound) |held| {
                if (javascript_binds_a_module(context, held)) return true;
            } else if (std.mem.eql(u8, object_name, "_")) {
                return true;
            } else {}
        }
    }

    const target = javascript_member_target(context, object, property_name) orelse return false;
    return javascript_function_drops_error(context, target);
}

fn javascript_function_drops_error(context: *const Context, function_view: JsView) bool {
    assert(is_script(context.front.language));
    assert(function_view.index() < function_view.node_count());

    const function = function_view.as_function() orelse return false;
    const body = function.body() orelse return false;
    const ignored = javascript_first_parameter_name(context, function_view);

    if (body.kind() == .statement_block) {
        return javascript_block_drops_error(context, body, &.{
            .allow_jumps = false,
            .ignored = ignored,
        });
    }

    return javascript_arrow_body_drops_error(context, body, ignored);
}

fn javascript_first_parameter_name(context: *const Context, function_view: JsView) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(function_view.index() < function_view.node_count());

    if (function_view.child_first_of(.formal_parameters)) |parameters| {
        const first = parameters.child_first() orelse return null;
        return javascript_parameter_leaf_name(context, first);
    }

    const first = function_view.child_first() orelse return null;
    if (first.kind() != .identifier_node) return null;

    const name = first.text(context.source);
    return if (name.len > 0) name else null;
}

fn javascript_parameter_leaf_name(context: *const Context, parameter: JsView) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(parameter.index() < parameter.node_count());

    if (parameter.kind() == .identifier_node) {
        const name = parameter.text(context.source);
        return if (name.len > 0) name else null;
    }

    const inner = parameter.child_first() orelse return null;
    if (inner.kind() != .identifier_node) return null;

    const name = inner.text(context.source);
    return if (name.len > 0) name else null;
}

fn javascript_arrow_body_drops_error(
    context: *const Context,
    body: JsView,
    ignored: ?[]const u8,
) bool {
    assert(is_script(context.front.language));
    assert(body.index() < body.node_count());

    const unwrapped = javascript_unwrap_expression(body);

    if (unwrapped.kind() == .unary_expression) {
        if (unwrapped.holds(.void_keyword)) {
            const operand = unwrapped.child_first() orelse return false;
            return javascript_expression_is_inert(context, operand, ignored);
        }
    }

    return javascript_expression_is_literal(context, unwrapped);
}

fn javascript_block_drops_error(
    context: *const Context,
    block: JsView,
    options: *const struct { allow_jumps: bool, ignored: ?[]const u8 },
) bool {
    assert(is_script(context.front.language));
    assert(block.kind() == .statement_block);

    var children = block.children();
    var only: ?JsView = null;

    for (0..block.node_count()) |_| {
        const statement = children.next() orelse break;
        if (statement.kind() == .empty_statement) continue;
        if (javascript_statement_is_inert(context, statement, options.ignored)) continue;
        if (only != null) return false;

        only = statement;
    }

    const statement = only orelse return true;

    return switch (statement.kind()) {
        .break_statement, .continue_statement => options.allow_jumps,
        .return_statement => {
            const value = statement.child_first() orelse return true;
            return javascript_expression_is_literal(context, value);
        },
        else => false,
    };
}

fn javascript_statement_is_inert(
    context: *const Context,
    statement: JsView,
    ignored: ?[]const u8,
) bool {
    assert(is_script(context.front.language));
    assert(statement.index() < statement.node_count());

    if (statement.kind() != .expression_statement) return false;

    const expression = statement.child_first() orelse return false;
    return javascript_expression_is_inert(context, expression, ignored);
}

fn javascript_expression_is_inert(
    context: *const Context,
    root: JsView,
    ignored: ?[]const u8,
) bool {
    assert(is_script(context.front.language));
    assert(root.index() < root.node_count());

    var current = root;

    for (0..literal_depth_max) |_| {
        current = javascript_unwrap_expression(current);

        if (current.kind() == .unary_expression) {
            if (current.holds(.void_keyword)) {
                current = current.child_first() orelse return false;

                continue;
            }
        }

        if (current.kind() == .identifier_node) {
            const name = ignored orelse return false;
            return std.mem.eql(u8, current.text(context.source), name);
        }

        return javascript_expression_is_literal(context, current);
    }

    return false;
}

fn javascript_discard_report(context: *const Context, sink: *Sink, node: JsView) void {
    assert(is_script(context.front.language));
    assert(node.index() < node.node_count());

    if (node.kind() != .lexical_declaration) return;

    if (node.parent()) |parent| {
        if (parent.kind() == .export_statement) return;
    }

    var declarators = node.children_of(.variable_declarator);
    const single = declarators.count() == 1;

    for (0..node.node_count()) |_| {
        const held = declarators.next() orelse break;
        const declarator = held.as_declarator() orelse continue;
        const target = declarator.target() orelse continue;
        if (target.kind() != .identifier_node) continue;

        const name = target.text(context.source);
        if (!std.mem.startsWith(u8, name, discard_name)) continue;
        if (javascript_binding_is_read(context, target.span())) continue;

        const raw_value = declarator.value() orelse continue;
        const call = javascript_unwrap_discard_call(raw_value) orelse continue;
        if (!javascript_call_is_fallible(context, context.view(call.index()))) continue;

        const span = if (single) node.span() else held.span();

        sink.report(span, "the call's error is assigned away; handle it or crash on it by name");
    }
}

fn javascript_binding_is_read(context: *const Context, name_span: Span) bool {
    const bindings = context.front.bindings();

    assert(is_script(context.front.language));
    assert(name_span.end() <= context.source.len);

    var candidates = context.names().bindings_at(name_span.offset);
    var found: ?u32 = null;

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse break;
        const binding = bindings.at(index);
        if (binding.name.offset != name_span.offset) continue;
        if (binding.name.length != name_span.length) continue;

        found = index;

        break;
    }

    const bound = found orelse return true;
    var references = bindings.references_of(bound);

    for (0..references.remaining) |_| {
        const reference = references.next() orelse break;
        if (!reference.is_store) return true;
    }

    return false;
}

fn javascript_unwrap_discard_call(root: JsView) ?JsView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..literal_depth_max) |_| {
        current = javascript_unwrap_expression(current);

        if (current.kind() == .call_expression) return current;

        if (current.kind() == .await_expression) {
            current = current.child_first() orelse return null;

            continue;
        }

        if (current.kind() == .unary_expression) {
            if (current.holds(.void_keyword)) {
                current = current.child_first() orelse return null;

                continue;
            }
        }

        return null;
    }

    return null;
}

fn javascript_expression_is_literal(context: *const Context, root: JsView) bool {
    assert(is_script(context.front.language));
    assert(root.index() < context.front.node_count());

    var pending: [swallow_depth_max]JsView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..swallow_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .false, .null, .number_node, .regex_node, .string_node, .true, .undefined => {},
            .template_string => {
                if (current.child_first_of(.template_substitution) != null) return false;
            },
            .as_expression, .parenthesized_expression, .satisfies_expression => {
                const inner = current.child_first() orelse return false;
                if (!javascript_push_view(&pending, &count, inner)) return false;
            },
            .type_assertion => {
                const inner = current.children().last() orelse return false;
                if (!javascript_push_view(&pending, &count, inner)) return false;
            },
            .unary_expression => {
                if (current.holds(.delete_keyword)) return false;

                const inner = current.child_first() orelse return false;
                if (!javascript_push_view(&pending, &count, inner)) return false;
            },
            .array => {
                if (!javascript_push_array_items(&pending, &count, current)) return false;
            },
            .object => {
                if (!javascript_push_object_values(&pending, &count, current)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn javascript_push_view(pending: *[swallow_depth_max]JsView, count: *u32, view: JsView) bool {
    assert(count.* <= swallow_depth_max);
    assert(view.index() < view.node_count());

    if (count.* >= swallow_depth_max) return false;

    pending[count.*] = view;
    count.* += 1;

    return true;
}

fn javascript_push_array_items(
    pending: *[swallow_depth_max]JsView,
    count: *u32,
    array: JsView,
) bool {
    assert(array.kind() == .array);
    assert(count.* <= swallow_depth_max);

    var items = array.children();

    for (0..swallow_steps_max) |_| {
        const item = items.next() orelse return true;
        if (!javascript_push_view(pending, count, item)) return false;
    }

    return false;
}

fn javascript_push_object_values(
    pending: *[swallow_depth_max]JsView,
    count: *u32,
    object: JsView,
) bool {
    assert(object.kind() == .object);
    assert(count.* <= swallow_depth_max);

    var members = object.children();

    for (0..swallow_steps_max) |_| {
        const member = members.next() orelse return true;
        if (member.kind() != .pair) return false;

        const key = member.child_first() orelse return false;

        switch (key.kind()) {
            .number_node, .property_identifier, .string_node => {},
            else => return false,
        }

        const value = member.children().last() orelse return false;
        if (value.index() == key.index()) return false;
        if (!javascript_push_view(pending, count, value)) return false;
    }

    return false;
}

fn javascript_statement_explained(context: *const Context, start: JsView) bool {
    assert(is_script(context.front.language));
    assert(start.index() < context.front.node_count());

    var current = start;

    for (0..call_start_steps_max) |_| {
        const parent = current.parent() orelse break;

        switch (parent.kind()) {
            .class_static_block,
            .else_clause,
            .program,
            .statement_block,
            .switch_case,
            .switch_default,
            => break,
            else => {},
        }

        const stated = switch (current.kind()) {
            .expression_statement, .return_statement => true,
            else => false,
        };

        if (stated) {
            const line = context.line_of(current.span().offset);
            if (javascript_explained_above_line(context, line)) return true;
        }

        current = parent;
    }

    return javascript_explained_above_line(context, context.line_of(current.span().offset));
}

fn javascript_explained_above_line(context: *const Context, line: u32) bool {
    assert(is_script(context.front.language));
    assert(line < context.line_count());

    const line_span = context.line_span(line);
    const first = context.lexer_index_from(line_span.offset);
    if (first >= context.tokens.len) return false;

    for (context.tokens[first..]) |token| {
        if (token.offset >= line_span.end()) break;
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (token.kind == .block_end) return false;

        break;
    }

    var cursor = first;
    var line_current = line;
    var explained = false;

    for (0..explanation_lines_max) |_| {
        if (cursor == 0) break;

        const comment = context.tokens[cursor - 1];
        if (comment.kind != .comment) break;
        if (context.line_of(comment.end() - 1) + 1 != line_current) break;
        if (!opens_its_line(context, comment)) break;
        if (defers_the_handling(context, comment)) return false;

        if (explains_a_swallow(context, comment)) explained = true;

        cursor -= 1;
        line_current = context.line_of(comment.offset);
    }

    return explained;
}

fn javascript_bare_report(context: *const Context, sink: *Sink, node: View) void {
    assert(is_script(context.front.language));
    assert(node.category() == .call);

    const js_call = node.javascript;
    if (js_call.kind() != .call_expression) return;

    const discarding = javascript_discarding_expression(js_call) orelse return;
    if (!javascript_call_is_fallible(context, node)) return;

    sink.report(discarding.span(), "the call's error is dropped; handle it or crash on it by name");
}

fn javascript_discarding_expression(js_call: JsView) ?JsView {
    assert(js_call.kind() == .call_expression);
    assert(js_call.index() < js_call.node_count());

    var discarding = js_call;
    var held = js_call;

    for (0..discard_depth_max) |_| {
        const parent = held.parent() orelse return null;

        if (parent.kind() == .expression_statement) {
            const first = parent.child_first() orelse return null;
            if (first.index() != held.index()) return null;
            return discarding;
        }

        if (parent.kind() == .parenthesized_expression) {
            held = parent;

            continue;
        }

        if (parent.kind() == .await_expression) {
            discarding = parent;
            held = parent;

            continue;
        }

        if (parent.kind() == .unary_expression) {
            if (parent.holds(.void_keyword)) {
                discarding = parent;
                held = parent;

                continue;
            }
        }

        return null;
    }

    return null;
}

fn javascript_call_is_fallible(context: *const Context, node: View) bool {
    assert(is_script(context.front.language));
    assert(node.category() == .call);

    const call = node.javascript.as_call() orelse return false;
    const callee = call.callee() orelse return false;

    if (callee.kind() == .identifier_node) {
        return javascript_bare_callee_is_fallible(context, callee);
    }

    if (callee.kind() != .member_expression) return false;

    const member = callee.as_member() orelse return false;
    const object = member.object() orelse return false;
    const property = member.property() orelse return false;
    const method_name = property.text(context.source);
    if (method_name.len == 0) return false;

    if (javascript_member_target(context, object, method_name)) |target| {
        return javascript_signature_returns_an_error(context, target);
    }

    const receiver = context.view(object.index());
    const owner = context.tables.receiver_type_of(&.{
        .node = node,
        .receiver = receiver,
    }) orelse return false;

    const method = context.tables.method_of(&.{
        .held = owner,
        .name = method_name,
    }) orelse return false;

    return javascript_signature_returns_an_error(context, context.view(method.node).javascript);
}

fn javascript_bare_callee_is_fallible(context: *const Context, callee: JsView) bool {
    assert(is_script(context.front.language));
    assert(callee.kind() == .identifier_node);

    const bound = javascript_binding_at(context, callee.span()) orelse return false;
    const binding = context.front.bindings().at(bound);

    switch (binding.class) {
        .constant, .function, .local, .method => {},
        .field, .import, .other, .parameter, .type, .variant => return false,
    }

    const target = javascript_bound_function_view(context, bound) orelse return false;
    return javascript_signature_returns_an_error(context, target);
}

fn javascript_binding_at(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(span) orelse return null;
    const reference = bindings.reference_at(reference_index);

    assert(reference_index < bindings.reference_count());

    return switch (reference.resolution) {
        .bound => |held| if (held < bindings.count()) held else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn javascript_bound_function_view(context: *const Context, bound: u32) ?JsView {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return null;

    const declaring = context.view(binding.node).declaring_of().javascript;
    return javascript_function_of_declaration(declaring);
}

fn javascript_function_of_declaration(declaring: JsView) ?JsView {
    assert(declaring.index() < declaring.node_count());

    return switch (declaring.kind()) {
        .arrow_function,
        .function_declaration,
        .function_expression,
        .function_signature,
        .generator_function,
        .generator_function_declaration,
        .method_definition,
        .method_signature,
        => declaring,
        .variable_declarator => {
            const declarator = declaring.as_declarator() orelse return null;
            const raw = declarator.value() orelse return null;
            const value = javascript_unwrap_expression(raw);

            return switch (value.kind()) {
                .arrow_function, .function_expression, .generator_function => value,
                else => null,
            };
        },
        else => null,
    };
}

fn javascript_unwrap_expression(root: JsView) JsView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..literal_depth_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => {
                current = current.child_first() orelse return current;
            },
            .type_assertion => {
                current = current.children().last() orelse return current;
            },
            else => return current,
        }
    }

    return current;
}

fn javascript_member_target(
    context: *const Context,
    object: JsView,
    method_name: []const u8,
) ?JsView {
    assert(is_script(context.front.language));
    assert(method_name.len > 0);

    if (object.kind() != .identifier_node) return null;

    const bound = javascript_binding_at(context, object.span()) orelse return null;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return null;

    const bound_view = context.view(binding.node).javascript;
    const declaring = context.view(binding.node).declaring_of().javascript;

    if (declaring.kind() == .variable_declarator) {
        const declarator = declaring.as_declarator() orelse return null;
        const raw = declarator.value() orelse return null;
        const value = javascript_unwrap_expression(raw);
        if (value.kind() != .object) return null;
        return javascript_object_member(context, value, method_name);
    }

    const namespace = javascript_namespace_of(bound_view) orelse
        javascript_namespace_of(declaring) orelse return null;

    return javascript_namespace_export(context, namespace, method_name);
}

fn javascript_object_member(
    context: *const Context,
    object: JsView,
    method_name: []const u8,
) ?JsView {
    assert(object.kind() == .object);
    assert(method_name.len > 0);

    var members = context.listed(&.{
        .name = method_name,
        .role = .object_member,
        .within = object.span(),
    });

    for (0..members.remaining()) |_| {
        const member = context.view(members.next() orelse return null).javascript;
        const parent = member.parent() orelse continue;
        if (parent.index() != object.index()) continue;

        const name = NameLists.object_member_name(context, member) orelse continue;
        if (!std.mem.eql(u8, name, method_name)) continue;
        if (member.kind() == .method_definition) return member;

        const key = member.child_first() orelse continue;
        const raw_value = member.children().last() orelse continue;
        if (raw_value.index() == key.index()) continue;

        const value = javascript_unwrap_expression(raw_value);
        return javascript_function_of_declaration(value);
    }

    return null;
}

fn javascript_namespace_of(node: JsView) ?JsView {
    assert(node.index() < node.node_count());

    if (node.kind() == .internal_module) return node;
    if (node.kind() == .module) return node;

    const parent = node.parent() orelse return null;
    if (parent.kind() == .internal_module) return parent;
    if (parent.kind() == .module) return parent;
    return null;
}

fn javascript_namespace_export(
    context: *const Context,
    namespace: JsView,
    method_name: []const u8,
) ?JsView {
    assert(namespace.kind() == .internal_module or namespace.kind() == .module);
    assert(method_name.len > 0);

    const body = namespace.child_first_of(.statement_block) orelse return null;
    var statements = body.children();

    for (0..body.node_count()) |_| {
        const statement = statements.next() orelse return null;
        if (statement.kind() != .export_statement) continue;

        const exported = statement.child_first() orelse continue;
        if (javascript_exported_function(context, exported, method_name)) |found| return found;
    }

    return null;
}

fn javascript_exported_function(
    context: *const Context,
    exported: JsView,
    method_name: []const u8,
) ?JsView {
    assert(is_script(context.front.language));
    assert(method_name.len > 0);

    switch (exported.kind()) {
        .function_declaration, .function_signature, .generator_function_declaration => {
            const function = exported.as_function() orelse return null;
            const name_position = function.name_token() orelse return null;

            if (std.mem.eql(
                u8,
                exported.token_at(name_position).text(context.source),
                method_name,
            )) {
                return exported;
            }

            return null;
        },
        .lexical_declaration, .variable_declaration => {
            var declarators = exported.children_of(.variable_declarator);

            for (0..exported.node_count()) |_| {
                const held = declarators.next() orelse return null;
                const declarator = held.as_declarator() orelse continue;
                const target = declarator.target() orelse continue;
                if (!std.mem.eql(u8, target.text(context.source), method_name)) continue;
                return javascript_function_of_declaration(held);
            }

            return null;
        },
        else => return null,
    }
}

fn javascript_signature_returns_an_error(context: *const Context, fn_view: JsView) bool {
    assert(is_script(context.front.language));
    assert(fn_view.index() < context.front.node_count());

    const annotation = fn_view.child_first_of(.type_annotation) orelse return false;
    const inner = annotation.child_first() orelse return false;

    return spells_an_error(inner.text(context.source));
}

fn handler_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);

    const capture = capture_skip(context, index + 1);

    assert(capture.head > index);

    const silent: SilentBlock = silent: {
        if (silent_block_of(context, capture.head, capture.name)) |block| break :silent block;

        if (context.front.language == .zig) {
            if (zig_jump_drops_error(context, capture.head)) |end| {
                break :silent .{ .end = end, .falls_through = false };
            }
        }

        return;
    };

    const first = call_start(context, index);

    assert(first <= index);

    if (explained_above(context, first)) return;

    if (silent.falls_through) {
        if (zig_operand_read_later(context, .{ .after_end = silent.end, .index = index })) return;
    }

    sink.report(context.tokens[first].span(), "the handler drops the error it caught");
}

fn explained_above(context: *const Context, first: u32) bool {
    assert(first < context.tokens.len);

    const head = stream.line_start_of_token(context.tokens, context.source, first);
    var cursor = head;
    var line = context.line_of(context.tokens[head].offset);
    var explained = false;

    assert(head <= first);

    for (0..explanation_lines_max) |_| {
        if (cursor == 0) break;

        const comment = context.tokens[cursor - 1];
        if (comment.kind != .comment) break;
        if (context.line_of(comment.end() - 1) + 1 != line) break;
        if (!opens_its_line(context, comment)) break;
        if (defers_the_handling(context, comment)) return false;

        if (explains_a_swallow(context, comment)) explained = true;

        cursor -= 1;
        line = context.line_of(comment.offset);
    }

    return explained;
}

fn opens_its_line(context: *const Context, comment: Token) bool {
    assert(comment.kind == .comment);
    assert(comment.end() <= context.source.len);

    const span = context.line_span(context.line_of(comment.offset));

    assert(span.offset <= comment.offset);

    return scan.trim_ascii(context.source[span.offset..comment.offset]).len == 0;
}

fn defers_the_handling(context: *const Context, comment: Token) bool {
    assert(comment.kind == .comment);
    assert(comment.end() <= context.source.len);

    const text = context.text(comment);

    for (deferral_markers) |marker| {
        if (scan.find(&.{ .haystack = text, .needle = marker }) != null) return true;
    }

    return false;
}

fn explains_a_swallow(context: *const Context, comment: Token) bool {
    assert(comment.kind == .comment);
    assert(comment.end() <= context.source.len);

    const text = context.text(comment);

    for (directive_markers) |marker| {
        if (scan.find(&.{ .haystack = text, .needle = marker }) != null) return false;
    }

    for (explanation_words) |word| {
        if (scan.contains_folded(&.{ .haystack = text, .needle = word })) return true;
    }

    return false;
}

fn captures(context: *const Context, index: u32) bool {
    assert(index > 0);

    if (index >= context.tokens.len) return false;

    const token = context.tokens[index];
    const captured = std.mem.eql(u8, context.text(token), capture_bar);

    if (captured) assert(token.length == capture_bar.len);

    return captured;
}

fn capture_skip(context: *const Context, start: u32) Capture {
    assert(start > 0);
    assert(start <= context.tokens.len);

    const limit: u32 = @intCast(context.tokens.len);
    const first = significant_from(context, .{ .index = start, .limit = limit });
    const none: Capture = .{ .head = first, .name = null };
    if (first >= limit) return none;

    const token = context.tokens[first];

    if (context.front.language != .zig) {
        if (token.is_punctuation(.paren_open)) {
            const close = context.pairs.partner_of(first) orelse return none;

            assert(close > first);

            const name: ?[]const u8 = if (close == first + 2)
                text_of(context, first + 1)
            else
                null;

            return .{ .head = significant_after(context, close), .name = name };
        }
    }

    if (!std.mem.eql(u8, context.text(token), capture_bar)) return none;

    const end: u32 = @intCast(@min(first + capture_scan_max, context.tokens.len));

    for (context.tokens[first + 1 .. end], first + 1..) |held, offset| {
        if (!std.mem.eql(u8, context.text(held), capture_bar)) continue;

        const name: ?[]const u8 = if (offset == first + 2) text_of(context, first + 1) else null;

        assert(offset > first);
        assert(offset < end);

        return .{ .head = significant_after(context, @intCast(offset)), .name = name };
    }

    return none;
}

fn block_is_silent(
    context: *const Context,
    options: *const struct { capture: ?[]const u8, start: u32 },
) bool {
    if (options.capture) |name| assert(name.len > 0);
    assert(options.start <= context.tokens.len);

    return silent_block_of(context, options.start, options.capture) != null;
}

fn silent_block_of(context: *const Context, start: u32, capture: ?[]const u8) ?SilentBlock {
    if (capture) |name| assert(name.len > 0);
    assert(start <= context.tokens.len);

    if (start >= context.tokens.len) return null;
    if (context.tokens[start].kind != .block_start) return null;

    var cursor = significant_after(context, start);

    assert(cursor > start);

    if (closes_a_block(context, cursor)) return .{ .end = cursor, .falls_through = true };

    if (capture) |name| {
        if (discard_statement_end(context, cursor, name)) |after| {
            cursor = after;

            if (closes_a_block(context, cursor)) return .{ .end = cursor, .falls_through = true };
        }
    }

    if (context.front.language != .zig) return null;

    const jump_end = zig_jump_drops_error(context, cursor) orelse return null;
    var after = significant_after(context, jump_end);

    if (punctuation_is(context, after, .semicolon)) after = significant_after(context, after);

    assert(after > jump_end);

    if (!closes_a_block(context, after)) return null;
    return .{ .end = after, .falls_through = false };
}

fn discard_statement_end(context: *const Context, cursor: u32, name: []const u8) ?u32 {
    assert(name.len > 0);
    assert(cursor <= context.tokens.len);

    if (!text_is(context, cursor, discard_name)) return null;
    if (!punctuation_is(context, cursor + 1, .assign)) return null;
    if (!text_is(context, cursor + 2, name)) return null;

    var after = significant_after(context, cursor + 2);

    if (punctuation_is(context, after, .semicolon)) after = significant_after(context, after);

    assert(after > cursor + 2);

    return after;
}

fn zig_jump_drops_error(context: *const Context, start: u32) ?u32 {
    assert(context.front.language == .zig);
    assert(start <= context.tokens.len);

    if (start >= context.tokens.len) return null;

    const token = context.tokens[start];

    if (token.is_keyword(.@"return")) {
        const next = significant_after(context, start);
        if (zig_expression_stops(context, next)) return start;

        const literal_end = zig_literal_fallback_end(context, &.{
            .capture = null,
            .start = next,
        }) orelse return null;

        if (!zig_expression_stops(context, significant_after(context, literal_end))) return null;
        return literal_end;
    }

    if (token.is_keyword(.@"continue")) return zig_labeled_jump_end(context, start);
    if (token.is_keyword(.@"break")) return zig_labeled_jump_end(context, start);

    return null;
}

fn zig_labeled_jump_end(context: *const Context, start: u32) ?u32 {
    assert(context.front.language == .zig);
    assert(start < context.tokens.len);

    const next = significant_after(context, start);
    if (zig_expression_stops(context, next)) return start;
    if (!punctuation_is(context, next, .colon)) return null;

    const label = significant_after(context, next);
    if (label >= context.tokens.len) return null;
    if (context.tokens[label].kind != .identifier) return null;

    const after_label = significant_after(context, label);
    if (zig_expression_stops(context, after_label)) return label;

    const literal_end = zig_literal_fallback_end(context, &.{
        .capture = null,
        .start = after_label,
    }) orelse return null;

    if (!zig_expression_stops(context, significant_after(context, literal_end))) return null;
    return literal_end;
}

fn zig_expression_stops(context: *const Context, index: u32) bool {
    assert(context.front.language == .zig);
    assert(index <= context.tokens.len);

    if (index >= context.tokens.len) return true;

    const token = context.tokens[index];

    if (token.kind == .block_end) return true;
    if (token.is_keyword(.branch_else)) return true;
    if (token.is_keyword(.except)) return true;

    return switch (token.kind) {
        .punctuation => |held| switch (held) {
            .bracket_close, .comma, .paren_close, .semicolon => true,
            else => false,
        },
        else => false,
    };
}

fn significant_after(context: *const Context, index: u32) u32 {
    assert(index <= context.tokens.len);

    const count: u32 = @intCast(context.tokens.len);
    const next = @min(index + 1, count);

    const found = stream.significant_next(context.tokens, .{
        .from = next,
        .until = count,
    }) orelse count;

    assert(found >= next);
    assert(found <= count);

    return found;
}

fn callback_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const name = context.text(token);
    if (!scan.word_in(&handler_names, name)) return;
    if (index == 0) return;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return;

    const arguments = context.pairs.arguments_of(index + 1) orelse return;
    const open = arguments.first;
    const close = arguments.last;

    assert(open < close);

    const first = if (std.mem.eql(u8, name, then_name)) first: {
        const end = context.pairs.argument_end(open + 1, arguments);
        if (end == close) return;

        break :first end + 1;
    } else open + 1;

    assert(first <= close);

    if (!empty_function_literal(context, .{ .close = close, .first = first })) return;

    const end = context.tokens[close].end();

    assert(end > token.offset);

    sink.report(
        .{ .offset = token.offset, .length = end - token.offset },
        "the handler drops the error it caught",
    );
}

fn empty_function_literal(
    context: *const Context,
    options: struct { close: u32, first: u32 },
) bool {
    assert(options.first <= options.close);
    assert(options.close < context.tokens.len);

    const tokens = context.tokens[options.first..options.close];

    const block: u32 = for (tokens, 0..) |token, offset| {
        if (token.kind == .block_start) break @intCast(offset);
    } else return false;

    assert(block < tokens.len);

    if (!introduces_a_literal(context, tokens[0..block])) return false;

    if (!block_is_silent(context, &.{ .capture = null, .start = options.first + block })) {
        return false;
    }

    const end = significant_after(context, options.first + block);

    return significant_after(context, end) == options.close;
}

fn introduces_a_literal(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);

    for (tokens) |token| {
        if (token.is_keyword(.lambda)) return true;
        if (std.mem.eql(u8, context.text(token), arm_arrow)) return true;
    }

    return false;
}

fn fallback_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), or_else_word)) return;
    if (!follows_a_fallible_call(context, index)) return;
    if (index + 1 >= context.tokens.len) return;

    const silent = block_is_silent(context, &.{ .capture = null, .start = index + 1 });

    if (!silent) {
        if (!is_literal(context, index + 1)) return;
    }

    const last = if (silent) significant_after(context, index + 1) else index + 1;

    fallback_found(context, sink, .{ .index = index, .last = last });
}

fn catch_fallback_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.except));

    if (!std.mem.eql(u8, context.text(context.tokens[index]), catch_word)) return;

    const zig = context.front.language == .zig;

    if (!zig) {
        if (!follows_a_fallible_call(context, index)) return;
    }

    const capture = capture_skip(context, index + 1);
    const head = capture.head;
    if (head >= context.tokens.len) return;

    const last = if (zig)
        zig_literal_fallback_end(context, &.{
            .capture = capture.name,
            .start = head,
        }) orelse return
    else if (is_literal(context, head))
        head
    else
        return;

    if (zig) {
        if (zig_literal_continues(context, last, capture.name)) return;
        if (zig_operand_read_later(context, .{ .after_end = last, .index = index })) return;
    }

    fallback_found(context, sink, .{ .index = index, .last = last });
}

fn else_fallback_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.branch_else));

    if (context.front.language != .zig) return;

    const capture = capture_skip(context, index + 1);
    const head = capture.head;
    if (head >= context.tokens.len) return;

    const last = zig_literal_fallback_end(context, &.{
        .capture = capture.name,
        .start = head,
    }) orelse return;

    if (zig_literal_continues(context, last, capture.name)) return;
    if (zig_operand_read_later(context, .{ .after_end = last, .index = index })) return;

    fallback_found(context, sink, .{ .index = index, .last = last });
}

fn zig_literal_fallback_end(
    context: *const Context,
    options: *const struct { capture: ?[]const u8, start: u32 },
) ?u32 {
    assert(context.front.language == .zig);
    assert(options.start <= context.tokens.len);
    assert(options.capture == null or options.capture.?.len > 0);

    var cursor = options.start;
    var closes: [literal_depth_max]LiteralClose = undefined;
    var depth: u32 = 0;

    for (0..literal_depth_max) |_| {
        if (cursor >= context.tokens.len) return null;

        const token = context.tokens[cursor];

        if (token.is_punctuation(.paren_open)) {
            const close = context.pairs.partner_of(cursor) orelse return null;
            if (depth == literal_depth_max) return null;

            closes[depth] = .{ .index = close, .requires_semicolon = false };
            depth += 1;
            cursor = significant_after(context, cursor);

            continue;
        }

        if (token.kind == .identifier) {
            if (zig_wrapped_literal_start(context, cursor, options.capture)) |inner| {
                if (depth == literal_depth_max) return null;

                closes[depth] = inner.close;
                depth += 1;
                cursor = inner.value;

                continue;
            }
        }

        if (scan.word_in(&prefix_operators, context.text(token))) {
            cursor = significant_after(context, cursor);

            continue;
        }

        const leaf = if (token.is_punctuation(.dot))
            zig_dot_literal_end(context, cursor) orelse return null
        else if (is_literal(context, cursor))
            cursor
        else
            return null;

        return zig_literal_closed(context, leaf, closes[0..depth]);
    }

    return null;
}

fn zig_wrapped_literal_start(
    context: *const Context,
    cursor: u32,
    capture: ?[]const u8,
) ?WrappedLiteral {
    assert(context.front.language == .zig);
    assert(cursor < context.tokens.len);
    assert(context.tokens[cursor].kind == .identifier);
    assert(capture == null or capture.?.len > 0);

    if (std.mem.eql(u8, context.text(context.tokens[cursor]), as_builtin)) {
        const inner = zig_as_value_start(context, cursor) orelse return null;

        return .{
            .close = .{ .index = inner.close, .requires_semicolon = false },
            .value = inner.value,
        };
    }

    return zig_labeled_block_value_start(context, cursor, capture);
}

fn zig_labeled_block_value_start(
    context: *const Context,
    label_index: u32,
    capture: ?[]const u8,
) ?WrappedLiteral {
    assert(context.front.language == .zig);
    assert(label_index < context.tokens.len);
    assert(context.tokens[label_index].kind == .identifier);
    assert(capture == null or capture.?.len > 0);

    const colon = significant_after(context, label_index);
    if (!punctuation_is(context, colon, .colon)) return null;
    if (context.tokens[colon].length != 1) return null;

    const open = significant_after(context, colon);
    if (open >= context.tokens.len) return null;
    if (context.tokens[open].kind != .block_start) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    var cursor = significant_after(context, open);

    if (capture) |name| {
        if (!std.mem.eql(u8, name, discard_name)) {
            for (0..capture_discard_max) |_| {
                cursor = discard_statement_end(context, cursor, name) orelse break;
            }
        }
    }

    if (cursor >= close) return null;
    if (!context.tokens[cursor].is_keyword(.@"break")) return null;

    const break_colon = significant_after(context, cursor);
    if (!punctuation_is(context, break_colon, .colon)) return null;
    if (context.tokens[break_colon].length != 1) return null;

    const break_label = significant_after(context, break_colon);
    if (break_label >= close) return null;
    if (context.tokens[break_label].kind != .identifier) return null;

    const label = context.text(context.tokens[label_index]);
    if (!std.mem.eql(u8, context.text(context.tokens[break_label]), label)) return null;

    const value = significant_after(context, break_label);
    if (value >= close) return null;
    if (punctuation_is(context, value, .semicolon)) return null;

    return .{
        .close = .{ .index = close, .requires_semicolon = true },
        .value = value,
    };
}

fn zig_literal_closed(context: *const Context, leaf: u32, closes: []const LiteralClose) ?u32 {
    assert(leaf < context.tokens.len);
    assert(closes.len <= literal_depth_max);

    var end = leaf;

    for (0..closes.len) |step| {
        const expected = closes[closes.len - 1 - step];
        var next = significant_after(context, end);

        if (expected.requires_semicolon) {
            if (!punctuation_is(context, next, .semicolon)) return null;

            next = significant_after(context, next);
        } else {
            if (punctuation_is(context, next, .comma)) next = significant_after(context, next);
        }

        if (next != expected.index) return null;

        end = expected.index;
    }

    return end;
}

fn zig_as_value_start(context: *const Context, start: u32) ?struct { close: u32, value: u32 } {
    assert(context.front.language == .zig);
    assert(start < context.tokens.len);

    const open = significant_after(context, start);
    if (!punctuation_is(context, open, .paren_open)) return null;

    const arguments = context.pairs.arguments_of(open) orelse return null;
    const type_end = context.pairs.argument_end(open + 1, arguments);
    if (type_end >= arguments.last) return null;

    const value = significant_after(context, type_end);
    if (value >= arguments.last) return null;

    const value_end = context.pairs.argument_end(value, arguments);
    if (value_end != arguments.last) return null;

    return .{ .close = arguments.last, .value = value };
}

fn zig_dot_literal_end(context: *const Context, dot: u32) ?u32 {
    assert(context.front.language == .zig);
    assert(dot < context.tokens.len);

    const next = significant_after(context, dot);
    if (next >= context.tokens.len) return null;

    if (context.tokens[next].kind == .block_start) {
        const after = significant_after(context, next);
        if (!closes_a_block(context, after)) return null;
        return after;
    }

    if (context.tokens[next].kind != .identifier) return null;

    const after = significant_after(context, next);
    if (after < context.tokens.len) {
        const held = context.tokens[after];
        if (held.kind == .block_start) return null;
        if (held.opens_a_group()) return null;
        if (held.is_punctuation(.dot)) return null;
    }

    return next;
}

fn zig_literal_continues(context: *const Context, last: u32, capture: ?[]const u8) bool {
    assert(context.front.language == .zig);
    assert(last < context.tokens.len);
    assert(capture == null or capture.?.len > 0);

    const after = significant_after(context, last);
    if (after >= context.tokens.len) return false;

    const held = context.tokens[after];

    if (held.kind == .block_start) return true;
    if (held.opens_a_group()) return true;
    if (held.is_punctuation(.dot)) return true;

    const name = capture orelse return false;
    if (std.mem.eql(u8, name, discard_name)) return false;

    return !zig_expression_stops(context, after);
}

fn follows_a_fallible_call(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;
    if (!context.tokens[index - 1].is_punctuation(.paren_close)) return false;

    const open = context.pairs.open_of(index - 1) orelse return false;

    assert(open < index - 1);

    return callee_is_fallible(context, open);
}

fn is_literal(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    return switch (token.kind) {
        .number, .string => true,
        else => scan.word_in(&fallback_words, context.text(token)),
    };
}

fn fallback_found(
    context: *const Context,
    sink: *Sink,
    options: struct { index: u32, last: u32 },
) void {
    assert(options.index > 0);
    assert(options.last > options.index);
    assert(options.last < context.tokens.len);

    const first = if (context.tokens[options.index].is_keyword(.branch_else))
        options.index
    else
        call_start(context, options.index - 1);

    const start = context.tokens[first].offset;
    const end = context.tokens[options.last].end();

    assert(first <= options.index);
    assert(start < end);

    if (context.front.language == .zig) {
        if (explained_above(context, first)) return;
    }

    sink.report(
        .{ .offset = start, .length = end - start },
        "the fallback hides the error; handle it or crash on it by name",
    );
}

fn error_switch_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);

    const capture = capture_skip(context, index + 1);
    const name = capture.name orelse return;
    const located = switch_heading(context, capture.head, name) orelse return;
    if (!switches_on(context, located.switched, name)) return;

    const prong = silent_else_prong(context, located.switched) orelse return;

    assert(prong.start > located.switched);
    assert(prong.end >= prong.start);
    assert(prong.end < context.tokens.len);

    if (prong.falls_through) {
        if (zig_operand_read_later(context, .{
            .after_end = located.block_end,
            .index = index,
        })) {
            return;
        }
    }

    const start = context.tokens[prong.start].offset;
    const end = context.tokens[prong.end].end();

    sink.report(
        .{ .offset = start, .length = end - start },
        "the else prong drops every error the switch does not name",
    );
}

fn switch_heading(context: *const Context, head: u32, name: []const u8) ?SwitchInBlock {
    assert(name.len > 0);
    assert(head <= context.tokens.len);

    if (head >= context.tokens.len) return null;

    if (context.tokens[head].is_keyword(.match)) {
        const end = switch_close_of(context, head) orelse return null;

        return .{ .block_end = end, .switched = head };
    }

    if (context.tokens[head].kind != .block_start) return null;

    const block_close = context.pairs.partner_of(head) orelse return null;
    const depth = context.pairs.depth_of(head) + 1;
    var found: ?u32 = null;

    for (head + 1..block_close) |position| {
        const index: u32 = @intCast(position);
        if (context.pairs.depth_of(index) != depth) continue;
        if (!context.tokens[index].is_keyword(.match)) continue;
        if (!switches_on(context, index, name)) continue;

        found = index;
        break;
    }

    const switched = found orelse return null;
    const switch_close = switch_close_of(context, switched) orelse return null;

    assert(switch_close < block_close);

    if (name_read_in_range(context, &.{ .end = switched, .name = name, .start = head + 1 })) {
        return null;
    }

    if (name_read_in_range(
        context,
        &.{ .end = block_close, .name = name, .start = switch_close + 1 },
    )) {
        return null;
    }

    return .{ .block_end = block_close, .switched = switched };
}

fn switch_close_of(context: *const Context, switched: u32) ?u32 {
    assert(switched < context.tokens.len);
    assert(context.tokens[switched].is_keyword(.match));

    const open = significant_after(context, switched);
    if (!punctuation_is(context, open, .paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    const body = significant_after(context, close);
    if (body >= context.tokens.len) return null;
    if (context.tokens[body].kind != .block_start) return null;

    return context.pairs.partner_of(body);
}

fn name_read_in_range(
    context: *const Context,
    options: *const struct { end: u32, name: []const u8, start: u32 },
) bool {
    assert(options.name.len > 0);
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var index = options.start;

    for (0..options.end - options.start) |_| {
        if (index >= options.end) break;

        if (discard_statement_end(context, index, options.name)) |after| {
            index = after;
            continue;
        }

        const token = context.tokens[index];

        if (token.kind == .identifier) {
            if (std.mem.eql(u8, context.text(token), options.name)) {
                const fielded = index > 0 and context.tokens[index - 1].is_punctuation(.dot);
                if (!fielded) return true;
            }
        }

        index += 1;
    }

    return false;
}

fn switches_on(context: *const Context, switched: u32, name: []const u8) bool {
    assert(switched < context.tokens.len);
    assert(name.len > 0);

    if (!punctuation_is(context, switched + 1, .paren_open)) return false;
    if (!text_is(context, switched + 2, name)) return false;
    return punctuation_is(context, switched + 3, .paren_close);
}

fn silent_else_prong(context: *const Context, switched: u32) ?SilentProng {
    assert(switched + 3 < context.tokens.len);

    const body = significant_after(context, switched + 3);
    if (body >= context.tokens.len) return null;
    if (context.tokens[body].kind != .block_start) return null;

    const close = context.pairs.partner_of(body) orelse return null;
    const depth = context.pairs.depth_of(body) + 1;

    assert(close > body);

    for (body + 1..close) |position| {
        const index: u32 = @intCast(position);

        assert(index < close);

        if (context.pairs.depth_of(index) != depth) continue;
        if (!text_is(context, index, else_word)) continue;

        const arrow = significant_after(context, index);
        if (!text_is(context, arrow, arm_arrow)) continue;

        if (silent_prong_body(context, .{ .arrow = arrow, .else_index = index })) |prong| {
            return prong;
        }
    }

    return null;
}

fn silent_prong_body(
    context: *const Context,
    options: struct { arrow: u32, else_index: u32 },
) ?SilentProng {
    assert(options.else_index < options.arrow);
    assert(options.arrow < context.tokens.len);

    const after_arrow = significant_after(context, options.arrow);
    const capture = capture_skip(context, after_arrow);
    const head = capture.head;
    if (head >= context.tokens.len) return null;

    if (silent_block_of(context, head, capture.name)) |block| {
        return .{
            .end = block.end,
            .falls_through = block.falls_through,
            .start = options.else_index,
        };
    }

    if (context.front.language != .zig) return null;

    if (zig_jump_drops_error(context, head)) |end| {
        return .{ .end = end, .falls_through = false, .start = options.else_index };
    }

    const literal_end = zig_literal_fallback_end(context, &.{
        .capture = capture.name,
        .start = head,
    }) orelse return null;

    if (!zig_expression_stops(context, significant_after(context, literal_end))) return null;

    return .{ .end = literal_end, .falls_through = true, .start = options.else_index };
}

fn error_arm_report(context: *const Context, sink: *Sink, index: u32) void {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!std.mem.eql(u8, context.text(token), error_variant)) return;
    if (!punctuation_is(context, index + 1, .paren_open)) return;

    const arguments = context.pairs.arguments_of(index + 1) orelse return;
    const open = arguments.first;
    const close = arguments.last;
    if (names_a_variant(context, .{ .close = close, .open = open })) return;

    const capture: ?[]const u8 = if (close == open + 2) text_of(context, open + 1) else null;
    const head = arm_head(context, close) orelse return;

    assert(open == index + 1);
    assert(head > close);

    if (head >= context.tokens.len) return;

    const silent = block_is_silent(context, &.{ .capture = capture, .start = head });

    if (!silent) {
        const unit = context.tokens[head].is_punctuation(.paren_open) and
            punctuation_is(context, head + 1, .paren_close);

        if (!unit) return;
    }

    const last = if (silent) significant_after(context, head) else head + 1;
    const end = context.tokens[last].end();

    assert(last > head);
    assert(end > token.offset);

    sink.report(
        .{ .offset = token.offset, .length = end - token.offset },
        "the error arm catches the error and does nothing with it",
    );
}

fn names_a_variant(context: *const Context, options: struct { close: u32, open: u32 }) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    for (context.tokens[options.open + 1 .. options.close]) |token| {
        if (context.is_path_separator(token)) return true;
    }

    return false;
}

fn arm_head(context: *const Context, close: u32) ?u32 {
    assert(close <= context.tokens.len);

    const after = significant_after(context, close);
    if (after >= context.tokens.len) return null;

    assert(after > close);

    const token = context.tokens[after];
    if (std.mem.eql(u8, context.text(token), arm_arrow)) return significant_after(context, after);
    if (!token.is_punctuation(.assign)) return null;

    const end: u32 = @intCast(@min(after + 1 + pattern_scan_max, context.tokens.len));
    var depth: u32 = 0;

    assert(after < end);

    for (context.tokens[after + 1 .. end], after + 1..) |held, offset| {
        if (held.opens_a_group()) depth += 1;
        if (held.closes_a_group()) depth -|= 1;

        if (depth == 0) {
            if (held.kind == .block_start) {
                assert(context.tokens[offset].offset >= context.tokens[after].end());

                return @intCast(offset);
            }
        }

        if (held.is_punctuation(.semicolon)) return null;
    }

    return null;
}

fn bare_report(calls: *Calls, sink: *Sink, node: View) void {
    const context = calls.context;

    assert(node.span().end() <= context.source.len);

    if (context.conventions.compiler_rejects_a_dropped_error) return;
    if (invokes_a_macro(context, node)) return;

    const held = switch (context.front.language) {
        .odin => safety.odin_qualified_call_outer(node),
        .rust => safety.rust_awaited_by(node) orelse node,
        else => node,
    };

    const awaited = context.front.language == .rust and held.index() != node.index();
    const span = held.span();

    const grouped = grouped_range(context, .{
        .end = safety.span_end(context, span),
        .start = safety.span_start(context, span),
    });

    const first = grouped.start;
    const head = if (deferred(context, first)) first - 1 else first;

    assert(first <= grouped.end);
    assert(head <= first);

    switch (safety.header_part_of(context, .{ .head = head, .held = held })) {
        .condition => return,
        .outside => {
            if (!stream.opens_a_statement(context.tokens, head)) return;
            if (!ends_a_bare_statement(context, grouped.end)) return;
        },
        .statement => {},
    }

    if (!call_is_fallible(calls, &.{
        .awaited = awaited,
        .call = node,
        .is_bare = true,
        .node = held,
    })) return;

    sink.report(span, "the call's error is dropped; handle it or crash on it by name");
}

fn grouped_range(context: *const Context, range: Operand) Operand {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var grouped = range;

    for (0..discard_depth_max) |_| {
        if (grouped.end == 0) break;

        const open = context.significant_before(grouped.start) orelse break;
        const close = context.significant_after(grouped.end - 1) orelse break;
        if (!context.tokens[open].is_punctuation(.paren_open)) break;
        if (context.pairs.partner_of(open) != close) break;

        grouped = .{ .end = close + 1, .start = open };
    }

    assert(grouped.start <= range.start);
    assert(grouped.end >= range.end);

    return grouped;
}

fn invokes_a_macro(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    if (!context.conventions.macros_invoke_with_bang) return false;

    const call = node.as_call() orelse return false;
    const named = call.name_token() orelse return false;
    const name = context.front_token(named);
    const after = context.lexer_index_from(name.end());

    assert(name.end() <= context.source.len);

    if (after >= context.tokens.len) return false;
    return context.tokens[after].is_punctuation(.bang);
}

fn deferred(context: *const Context, first: u32) bool {
    assert(first <= context.tokens.len);

    if (first == 0) return false;

    const before = context.tokens[first - 1];
    if (!before.is_keyword(.other)) return false;

    const listed = scan.word_in(&defer_words, context.text(before));

    if (listed) assert(before.length > 0);

    return listed;
}

fn ends_a_bare_statement(context: *const Context, last: u32) bool {
    assert(last <= context.tokens.len);

    if (last == context.tokens.len) return true;

    const token = context.tokens[last];
    if (token.is_punctuation(.semicolon)) return true;
    if (context.conventions.returns_tail_expression) return false;
    if (token.kind == .block_end) return true;
    return !Token.is_significant(token.kind);
}

fn rust_method_is_fallible(calls: *Calls, options: *const CallQuery, callee: []const u8) bool {
    const context = calls.context;

    assert(context.front.language == .rust);

    if (!scan.word_listed(context.conventions.error_returning_methods, callee)) return false;

    calls.rust_resolver.prepare();

    const finding = rust_io_methods.finding_of(&calls.rust_resolver, .{
        .awaited = options.awaited,
        .call = options.call.rust,
    });

    return switch (finding) {
        .fallible => true,
        .function => |function| rust_function_is_fallible(calls, function, options.awaited),
        .other => false,
        .unknown => !options.is_bare,
    };
}

fn result_spells_an_error(context: *const Context, signature: View) bool {
    assert(signature.category() == .parameters);

    const result = safety.signature_result(signature) orelse return false;

    return results_spell_an_error(context, result);
}

fn names_an_import(context: *const Context, receiver: []const u8) bool {
    assert(receiver.len <= context.source.len);

    if (receiver.len == 0) return false;

    for (receiver) |byte| {
        if (!scan.is_identifier_part(byte)) return false;
    }

    var words = context.listed(&.{ .name = receiver, .role = .import_word });

    for (0..words.remaining()) |_| {
        const offset = words.next() orelse return false;
        if (std.mem.eql(u8, NameLists.word_at(context, offset), receiver)) return true;
    }

    return false;
}

fn default_report(calls: *Calls, sink: *Sink, node: View) void {
    const context = calls.context;
    const methods = context.conventions.error_default_methods;

    assert(node.category() == .call);

    if (methods.len == 0) return;

    const method = callee_leaf(context, node);
    if (!scan.word_listed(methods, method)) return;

    const receiver = receiver_call_target(node) orelse return;

    assert(receiver.call.category() == .call);

    if (propagates_first(node)) return;
    if (converts_an_absence(context, method, receiver.call)) return;
    if (crashes_in_its_fallback(context, node)) return;
    if (reads_its_error(context, node)) return;

    if (!chain_is_fallible(calls, &.{
        .awaited = receiver.awaited,
        .call = receiver.call,
        .is_bare = false,
        .node = node,
    })) return;

    sink.report(node.span(), "the default hides the error; handle it or crash on it by name");
}

fn converts_an_absence(context: *const Context, method: []const u8, receiver: View) bool {
    assert(receiver.category() == .call);

    if (!scan.word_in(&absence_methods, method)) return false;

    const discards = context.conventions.error_discard_methods;

    return !scan.word_listed(discards, callee_leaf(context, receiver));
}

fn crashes_in_its_fallback(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    const closure = fallback_closure(context, node) orelse return false;

    return crashes_only(context, .{ .body = closure.body, .end = closure.end });
}

fn reads_its_error(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    const closure = fallback_closure(context, node) orelse return false;
    const name = closure_parameter(context, closure) orelse return false;

    assert(name.len > 0);

    for (context.tokens[closure.body..closure.end]) |token| {
        const text = context.text(token);

        if (token.kind == .identifier) {
            if (std.mem.eql(u8, text, name)) return true;
        }

        if (token.kind == .string) {
            if (formats_the_name(&.{ .name = name, .text = text })) return true;
        }
    }

    return false;
}

fn fallback_closure(context: *const Context, node: View) ?Closure {
    assert(node.span().end() <= context.source.len);

    const call = node.as_call() orelse return null;
    var arguments = call.arguments();
    if (arguments.count() != 1) return null;

    const argument = arguments.next() orelse return null;
    if (argument.category() != .lambda) return null;

    const span = argument.span();
    const first = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());

    assert(first <= end);
    assert(end <= context.tokens.len);

    const body = closure_body_start(context, .{ .end = end, .first = first }) orelse return null;

    return .{ .body = body, .end = end, .first = first };
}

fn closure_parameter(context: *const Context, closure: Closure) ?[]const u8 {
    assert(closure.first < closure.body);
    assert(closure.body <= closure.end);

    for (context.tokens[closure.first .. closure.body - 1]) |token| {
        if (token.kind != .identifier) continue;

        const name = context.text(token);
        if (std.mem.startsWith(u8, name, discard_name)) return null;

        return name;
    }

    return null;
}

fn formats_the_name(options: *const struct { name: []const u8, text: []const u8 }) bool {
    assert(options.text.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));
    assert(options.name.len > 0);

    const text = options.text;
    const name = options.name;
    var cursor: u32 = 0;

    for (0..text.len + 1) |_| {
        const found = std.mem.findPos(u8, text, cursor, name) orelse return false;
        const end = found + name.len;

        cursor = @intCast(found + 1);

        if (end >= text.len) return false;

        switch (text[end]) {
            '}', ':' => {},
            else => continue,
        }

        var braces: u32 = 0;

        for (0..found) |_| {
            if (text[found - 1 - @as(usize, braces)] != '{') break;

            braces += 1;
        }

        if (braces % 2 == 1) return true;
    }

    return false;
}

fn closure_body_start(context: *const Context, options: struct { end: u32, first: u32 }) ?u32 {
    assert(options.first <= options.end);
    assert(options.end <= context.tokens.len);

    for (context.tokens[options.first..options.end], options.first..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.is_keyword(.lambda)) {
            if (token.length == closure_bars.len) {
                assert(index < options.end);

                return index + 1;
            }

            continue;
        }

        if (!token.is_punctuation(.other)) continue;
        if (!std.mem.eql(u8, context.text(token), capture_bar)) continue;

        assert(index < options.end);

        return index + 1;
    }

    return null;
}

fn crashes_only(context: *const Context, options: struct { body: u32, end: u32 }) bool {
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;
    const start = significant_from(context, .{ .index = options.body, .limit = options.end });
    if (start >= options.end) return false;

    var inner = start;
    var limit = options.end;

    if (tokens[start].kind == .block_start) {
        const partner = context.pairs.partner_of(start) orelse return false;
        if (partner >= options.end) return false;

        if (significant_from(context, .{
            .index = partner + 1,
            .limit = options.end,
        }) != options.end) return false;

        inner = significant_from(context, .{ .index = start + 1, .limit = partner });
        limit = partner;
    }

    if (inner + 2 >= limit) return false;
    if (!scan.word_in(&crash_macros, context.text(tokens[inner]))) return false;
    if (!tokens[inner + 1].is_punctuation(.bang)) return false;

    const closed = context.pairs.partner_of(inner + 2) orelse return false;
    if (closed >= limit) return false;

    var after = significant_from(context, .{ .index = closed + 1, .limit = limit });
    const semicolon_follows = after < limit and tokens[after].is_punctuation(.semicolon);

    if (semicolon_follows) {
        after = significant_from(context, .{ .index = after + 1, .limit = limit });
    }

    return after == limit;
}

fn significant_from(context: *const Context, options: struct { index: u32, limit: u32 }) u32 {
    assert(options.limit <= context.tokens.len);

    if (options.index >= options.limit) return options.limit;

    return stream.significant_next(context.tokens, .{
        .from = options.index,
        .until = options.limit,
    }) orelse options.limit;
}

fn propagates_first(node: View) bool {
    assert(node.category() == .call);

    const call = node.as_call() orelse return false;
    const receiver = call.receiver() orelse return false;

    assert(receiver.index() > node.index());

    return receiver.category() == .@"try";
}

fn receiver_call_target(node: View) ?CallTarget {
    assert(node.category() == .call);

    const call = node.as_call() orelse return null;
    const receiver = call.receiver() orelse return null;

    assert(receiver.index() > node.index());

    if (unwrap_call_target(receiver)) |target| return target;
    if (receiver.child_first_of(.call)) |inner| return .{ .awaited = false, .call = inner };
    return null;
}

fn unwrap_call_target(root: View) ?CallTarget {
    assert(root.index() < root.node_count());

    if (root.category() == .call) return .{ .awaited = false, .call = root };
    if (root != .rust) return null;

    var current = root.rust;
    var awaited = false;

    for (0..literal_depth_max) |_| {
        switch (current.kind()) {
            .expr_await => {
                awaited = true;
                current = current.child_first() orelse return null;
            },
            .expr_group, .expr_paren => {
                current = current.child_first() orelse return null;
            },
            .expr_call, .expr_method_call => {
                return .{ .awaited = awaited, .call = .{ .rust = current } };
            },
            else => return null,
        }
    }

    return null;
}

fn chain_is_fallible(calls: *Calls, options: *const CallQuery) bool {
    const context = calls.context;

    assert(options.call.span().end() <= context.source.len);
    assert(options.call.category() == .call);
    assert(options.node.span().end() <= context.source.len);

    var current = options.call;
    var awaited = options.awaited;

    for (0..safety.call_head_max) |_| {
        assert(current.category() == .call);

        if (call_is_fallible(calls, &.{
            .awaited = awaited,
            .call = current,
            .is_bare = options.is_bare,
            .node = options.node,
        })) return true;

        const callee = callee_leaf(context, current);
        if (!scan.word_listed(context.conventions.error_discard_methods, callee)) return false;

        const receiver = receiver_call_target(current) orelse return false;

        assert(receiver.call.index() > current.index());

        current = receiver.call;
        awaited = receiver.awaited;
    }

    return false;
}

fn callee_leaf(context: *const Context, call: View) []const u8 {
    assert(call.category() == .call);

    if (call.as_call()) |held| {
        if (held.name_token()) |named| return context.front_text(named);
    }

    const head = safety.call_head(context, call.span());

    assert(head.offset == call.span().offset);

    return leaf_name(context, head);
}

fn callee_is_fallible(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);

    if (open == 0) return false;

    const before = context.tokens[open - 1];
    if (before.kind != .identifier) return false;

    assert(before.offset <= context.tokens[open].offset);

    if (function_is_fallible(context, safety.resolved(context, context.text(before)))) return true;
    return qualified_token_is_stdlib_fallible(context, open - 1);
}

fn qualified_token_is_stdlib_fallible(context: *const Context, leaf_index: u32) bool {
    assert(leaf_index < context.tokens.len);

    const names = context.conventions.error_returning_names;
    if (names.len == 0) return false;

    const tokens = context.tokens;
    var first = leaf_index;

    for (0..safety.call_head_max) |_| {
        if (first < 2) break;

        const separator = tokens[first - 1];
        const joined = separator.is_punctuation(.dot) or context.is_path_separator(separator);
        if (!joined) break;
        if (tokens[first - 2].kind != .identifier) break;

        first -= 2;
    }

    const written = scan.trim_ascii(
        context.source[tokens[first].offset..tokens[leaf_index].end()],
    );

    if (written.len == 0) return false;
    return stdlib_name_is_fallible(context, written);
}

fn function_is_fallible(context: *const Context, name: []const u8) bool {
    assert(name.len <= context.source.len);

    const known = context.tables.function_of(name) orelse return false;

    assert(name.len > 0);
    assert(std.mem.eql(u8, known.name.text(context.source), name));

    return returns_an_error(context, known);
}

fn returns_an_error(context: *const Context, known: *const scylla.Calls.Function) bool {
    return signature_returns_an_error(context, context.view(known.node));
}

fn rust_function_is_fallible(calls: *const Calls, function: RustView, awaited: bool) bool {
    const context = calls.context;

    assert(context.front.language == .rust);
    assert(function.span().end() <= context.source.len);

    const returned = rust_functions.returned_by(&calls.rust_resolver, function);

    if (!awaited) {
        if (returned.future != .none) return false;
    }

    return switch (returned.output) {
        .never, .nothing, .unknown => false,
        .type => |spelled| spells_an_error(context.span_text(spelled.span())),
    };
}

fn nested_namesake(context: *const Context, node: View, name: []const u8) ?View {
    assert(node.span().end() <= context.source.len);

    if (name.len == 0) return null;

    const enclosing = context.function_at(node.span().offset) orelse return null;
    const outer = enclosing.span();
    var namesakes = context.nodes().nodes_of(&.{ .category = .function, .name = name });

    assert(outer.offset <= node.span().offset);

    for (0..context.front.node_count()) |_| {
        const candidate = namesakes.next() orelse return null;
        if (candidate.index() <= enclosing.index()) continue;
        if (candidate.span().offset >= outer.end()) return null;

        const function = candidate.as_function() orelse continue;
        const named = function.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(named), name)) return candidate;
    }

    return null;
}

fn signature_returns_an_error(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const function = view.as_function() orelse return false;

    if (context.front.language == .zig) {
        const spelled = support.returns_span(context, function) orelse return false;

        return zig_return_type_is_fallible(context, spelled);
    }

    const results = function.returns() orelse return false;

    return results_spell_an_error(context, results);
}

fn zig_return_type_is_fallible(context: *const Context, spelled: Span) bool {
    assert(context.front.language == .zig);
    assert(spelled.end() <= context.source.len);

    const tokens = context.tokens_in(spelled);
    if (tokens.len == 0) return false;

    const first = tokens[0];
    if (first.is_keyword(.branch)) return false;
    if (first.is_keyword(.match)) return false;

    var cursor: usize = 0;

    for (0..tokens.len) |_| {
        if (cursor >= tokens.len) break;

        const token = tokens[cursor];

        if (token.is_punctuation(.bang)) return true;
        if (token.is_keyword(.function)) return false;

        if (token.is_punctuation(.star)) {
            cursor += 1;
            continue;
        }

        if (std.mem.eql(u8, context.text(token), "?")) {
            cursor += 1;
            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            cursor = zig_skip_slice_prefix(tokens, cursor) orelse break;
            continue;
        }

        if (scan.word_in(&return_qualifiers, context.text(token))) {
            cursor = zig_skip_qualifier(tokens, cursor);
            continue;
        }

        break;
    }

    return spells_an_error(context.span_text(spelled));
}

fn zig_skip_slice_prefix(tokens: []const Token, open: usize) ?usize {
    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.bracket_open));

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, index| {
        if (token.is_punctuation(.bracket_open)) depth += 1;

        if (token.is_punctuation(.bracket_close)) {
            depth -|= 1;

            if (depth == 0) {
                const after = index + 1;

                assert(after > open);
                assert(after <= tokens.len);

                return after;
            }
        }
    }

    return null;
}

fn zig_skip_qualifier(tokens: []const Token, start: usize) usize {
    assert(start < tokens.len);
    assert(start <= std.math.maxInt(u32));

    const next = start + 1;

    assert(next <= tokens.len);

    if (next >= tokens.len) return next;
    if (!tokens[next].is_punctuation(.paren_open)) return next;

    var depth: u32 = 0;

    for (tokens[next..], next..) |token, index| {
        if (token.is_punctuation(.paren_open)) depth += 1;

        if (token.is_punctuation(.paren_close)) {
            depth -|= 1;

            if (depth == 0) {
                const after = index + 1;

                assert(after > next);
                assert(after <= tokens.len);

                return after;
            }
        }
    }

    return tokens.len;
}

fn results_spell_an_error(context: *const Context, results: View) bool {
    assert(results.index() < context.front.node_count());
    assert(results.span().end() <= context.source.len);

    switch (results) {
        .go => |held| {
            if (held.kind() == .field_list) return go_results_spell_an_error(held, context);
        },
        .odin => |held| {
            if (held.child_first_of(.tuple_type)) |tuple| {
                return odin_results_spell_an_error(tuple, context);
            }
        },
        else => {},
    }

    return spells_an_error(context.span_text(results.span()));
}

fn go_results_spell_an_error(results: GoView, context: *const Context) bool {
    assert(results.kind() == .field_list);
    assert(context.front.language == .go);

    var fields = results.children_of(.field);
    var last: []const u8 = "";
    var result_count: u32 = 0;

    for (0..context.front.node_count()) |_| {
        const child = fields.next() orelse break;
        const field = child.as_field() orelse continue;
        const spelled = field.type_of() orelse continue;

        last = spelled.text(context.source);
        if (spells_an_error(last)) return true;

        result_count += @max(field.names().remaining, 1);
    }

    if (result_count < 2) return false;
    return std.mem.eql(u8, last, "bool");
}

fn odin_results_spell_an_error(results: OdinView, context: *const Context) bool {
    assert(results.kind() == .tuple_type);
    assert(context.front.language == .odin);

    var children = results.children();
    var last: []const u8 = "";
    var result_count: u32 = 0;

    for (0..context.front.node_count()) |_| {
        const child = children.next() orelse break;

        result_count += 1;
        last = odin_result_type(child, context.source);
        if (spells_an_error(last)) return true;
    }

    if (result_count < 2) return false;
    return std.mem.eql(u8, last, "bool");
}

fn odin_result_type(result: OdinView, source: []const u8) []const u8 {
    assert(result.span().end() <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    return switch (result.kind()) {
        .default_type => {
            const value = result.children().last() orelse return "";
            return if (value.kind() == .boolean) "bool" else value.text(source);
        },
        .named_type => (result.child_first_of(.type) orelse return "").text(source),
        .type => result.text(source),
        else => "",
    };
}

fn spells_an_error(text: []const u8) bool {
    if (scan.contains_folded(&.{ .haystack = text, .needle = "error" })) return true;
    if (scan.contains_folded(&.{ .haystack = text, .needle = "errno" })) return true;
    if (scan.find(&.{ .haystack = text, .needle = "Result<" }) != null) return true;

    const trimmed = scan.trim_ascii(text);

    assert(trimmed.len <= text.len);

    if (std.mem.eql(u8, trimmed, "!")) return false;
    return std.mem.findScalar(u8, text, '!') != null;
}

fn call_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    if (context.front.language != .zig) return call_start_generic(context, index);

    const tokens = context.tokens;
    var cursor = index;

    if (tokens[cursor].is_keyword(.branch_else)) return cursor;

    if (tokens[cursor].is_keyword(.except)) {
        const before = context.significant_before(cursor) orelse return cursor;
        if (tokens[before].kind == .block_end) return cursor;
        if (!zig_continues_expression(context, tokens[before])) return cursor;

        cursor = before;
    }

    for (0..call_start_steps_max) |_| {
        if (tokens[cursor].closes_a_group()) {
            const open = context.pairs.open_of(cursor) orelse break;

            assert(open < cursor);

            cursor = open;
        }

        if (cursor == 0) break;

        const previous = tokens[cursor - 1];
        if (!zig_continues_expression(context, previous)) break;

        cursor -= 1;
    }

    assert(cursor <= index);

    return cursor;
}

fn call_start_generic(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    var first = stream.expression_start(context.tokens, context.source, index);

    for (0..safety.call_head_max) |_| {
        if (!context.tokens[first].is_punctuation(.paren_close)) break;

        const open = context.pairs.open_of(first) orelse break;

        assert(open < first);

        first = stream.expression_start(context.tokens, context.source, open);
    }

    assert(first <= index);

    return first;
}

fn zig_continues_expression(context: *const Context, token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(token.end() <= context.source.len);

    const continues = switch (token.kind) {
        .identifier => true,
        .keyword => |held| held == .import,
        .punctuation => |held| switch (held) {
            .bracket_close, .dot, .paren_close, .star => true,
            .other => std.mem.eql(u8, context.text(token), "?"),
            else => false,
        },
        else => false,
    };

    if (continues) assert(token.kind != .newline);

    return continues;
}

fn dropped_report(context: *const Context, sink: *Sink, node: View) void {
    assert(node.span().end() <= context.source.len);

    const methods = context.conventions.error_discard_methods;
    if (methods.len == 0) return;

    const bare = node.category() == .call;

    if (bare) {
        const parent = node.parent() orelse return;
        if (!safety.holds_statements(parent)) return;
    }

    const call = if (bare) node else node.children_of(.call).last() orelse return;
    const after = safety.span_end(context, call.span());

    assert(call.category() == .call);
    assert(after <= context.tokens.len);

    if (!punctuation_is(context, after, .semicolon)) return;

    const held = call.as_call() orelse return;
    const receiver = held.receiver() orelse return;
    const named = held.name_token() orelse return;

    assert(receiver.index() > call.index());
    assert(named < call.token_end());

    if (!scan.word_listed(methods, context.front_text(named))) return;

    sink.report(node.span(), "the error is dropped; handle it or crash on it by name");
}

fn discard_report(calls: *Calls, sink: *Sink, node: View) void {
    const context = calls.context;

    assert(node.span().end() <= context.source.len);

    const bound = bound_binding_of(context, node) orelse return;

    assert(bound.name.length > 0);

    if (!discards_the_binding(context, context.span_text(bound.name))) return;

    const target = discard_call_target(context, node, bound.assign) orelse {
        const value = node.child_first_of(.value) orelse return;
        const text = scan.trim_ascii(context.span_text(value.span()));
        if (!std.mem.eql(u8, text, error_name)) return;

        sink.report(node.span(), "the error is assigned away; handle it or crash on it by name");

        return;
    };

    assert(target.call.category() == .call);

    if (!chain_is_fallible(calls, &.{
        .awaited = target.awaited,
        .call = target.call,
        .is_bare = false,
        .node = node,
    })) return;

    sink.report(
        node.span(),
        "the call's error is assigned away; handle it or crash on it by name",
    );
}

fn discard_call_target(context: *const Context, node: View, assign: u32) ?CallTarget {
    assert(node.span().end() <= context.source.len);
    assert(assign < context.tokens.len);

    if (node.child_first_of(.call)) |call| {
        if (call.span().offset >= context.tokens[assign].end()) {
            return .{ .awaited = false, .call = call };
        }
    }

    if (context.front.language == .odin) {
        return odin_discard_call_target(context, node.odin, assign);
    }

    if (context.front.language != .rust) return null;

    if (node.as_declaration()) |declaration| {
        const value = declaration.value() orelse return null;
        return unwrap_call_target(value);
    }

    const rhs = node.children().last() orelse return null;
    if (rhs.span().offset < context.tokens[assign].end()) return null;
    return unwrap_call_target(rhs);
}

fn odin_discard_call_target(
    context: *const Context,
    node: scylla.odin.View,
    assign: u32,
) ?CallTarget {
    assert(context.front.language == .odin);
    assert(assign < context.tokens.len);

    const after = context.tokens[assign].end();
    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.span().offset < after) continue;
        if (child.kind() != .member_expression) return null;

        const last = child.children().last() orelse return null;
        if (last.kind() != .call_expression) return null;
        return .{ .awaited = false, .call = .{ .odin = last } };
    }

    return null;
}

fn bound_binding_of(context: *const Context, node: View) ?Binding {
    assert(node.span().end() <= context.source.len);

    const first = safety.span_start(context, node.span());
    const limit = safety.span_end(context, node.span());
    const end: u32 = @intCast(@min(limit, @min(first + bound_names_max, context.tokens.len)));
    const allow_space_type = !context.grammar.type_follows_colon and
        node.category() == .declaration;
    var state: BindingScan = .{};

    assert(first <= end);

    for (context.tokens[first..end], first..) |token, position| {
        const at: u32 = @intCast(position);

        const assigns = state.depth == 0 and state.angle_depth == 0 and state.index_depth == 0 and
            assigns_at(context, at);

        if (assigns) {
            const name = state.last orelse return null;

            if (state.index_last > first) {
                if (context.tokens[state.index_last - 1].is_punctuation(.dot)) return null;
            }

            return .{ .assign = at, .name = name };
        }

        if (token.kind == .newline) return null;
        if (token.is_punctuation(.semicolon)) return null;

        if (!state.in_type) {
            if (!binding_lhs_step(context, &state, token, at, allow_space_type)) return null;
            if (!state.in_type) continue;
        }

        binding_type_step(context, token, .{
            .angle_depth = &state.angle_depth,
            .depth = &state.depth,
        });
    }

    return null;
}

fn binding_lhs_step(
    context: *const Context,
    state: *BindingScan,
    token: Token,
    at: u32,
    allow_space_type: bool,
) bool {
    assert(at < context.tokens.len);
    assert(!state.in_type);
    assert(token.offset == context.tokens[at].offset);

    if (state.index_depth > 0) {
        if (token.is_punctuation(.bracket_open)) state.index_depth += 1;
        if (token.is_punctuation(.bracket_close)) state.index_depth -= 1;

        return true;
    }

    if (token.kind == .block_start) return false;

    const annotates = token.is_punctuation(.colon) and context.grammar.type_follows_colon;
    const calls = token.is_punctuation(.paren_open) and state.expect_separator;
    const chained = token.is_punctuation(.comma) or token.is_punctuation(.dot);
    const spaced_type = allow_space_type and state.expect_separator;

    if (annotates) {
        if (state.last == null) return false;

        state.in_type = true;

        return true;
    }

    if (token.kind == .identifier) {
        if (spaced_type) {
            state.in_type = true;

            return true;
        }

        state.last = token.span();
        state.index_last = at;
        state.expect_separator = true;

        return true;
    }

    if (chained) {
        state.expect_separator = false;

        return true;
    }

    if (spaced_type) {
        state.in_type = true;

        return true;
    }

    if (token.is_punctuation(.bracket_open)) {
        if (!state.expect_separator) return false;

        state.index_depth = 1;
        state.last = null;

        return true;
    }

    return !calls;
}

fn binding_type_step(
    context: *const Context,
    token: Token,
    options: struct { angle_depth: *u32, depth: *u32 },
) void {
    assert(token.end() <= context.source.len);
    assert(options.depth.* <= bound_names_max);

    if (token.opens_a_group_or_block()) {
        options.depth.* += 1;

        return;
    }

    if (token.closes_a_group_or_block()) {
        options.depth.* -|= 1;

        return;
    }

    if (options.depth.* > 0) return;

    if (token.is_punctuation(.less)) {
        options.angle_depth.* += 1;

        return;
    }

    if (token.is_punctuation(.greater)) {
        options.angle_depth.* -|= 1;

        return;
    }

    if (token.is_punctuation(.other)) {
        const text = context.text(token);
        if (std.mem.allEqual(u8, text, '>')) options.angle_depth.* -|= @intCast(text.len);
    }
}

fn discards_the_binding(context: *const Context, name: []const u8) bool {
    const prefix = context.grammar.discard_prefix;

    assert(name.len > 0);

    if (prefix.len == 0) return false;

    const discard = discard_word(prefix);

    assert(discard.len <= prefix.len);

    if (discard.len == 0) return false;
    if (std.mem.eql(u8, name, discard)) return true;
    if (context.front.language != .rust) return false;
    if (!std.mem.eql(u8, discard, discard_name)) return false;
    return std.mem.startsWith(u8, name, discard_name);
}

fn discard_word(prefix: []const u8) []const u8 {
    assert(prefix.len > 0);

    var words = std.mem.splitScalar(u8, prefix, ' ');

    for (0..prefix.len + 1) |_| {
        const word = words.next() orelse break;
        if (word.len == 0) continue;
        if (std.mem.eql(u8, word, binding_word)) continue;

        assert(word.len <= prefix.len);

        return word;
    }

    return "";
}

fn call_is_fallible(calls: *Calls, options: *const CallQuery) bool {
    const context = calls.context;

    assert(options.call.category() == .call);

    if (invokes_a_macro(context, options.call)) return false;

    const callee = safety.resolved(context, callee_leaf(context, options.call));
    const receiver = if (options.call.as_call()) |held| held.receiver() else null;

    if (context.front.language == .zig) {
        if (zig_call_is_fallible(context, options.call, receiver, callee)) |fallible| {
            return fallible;
        }
    }

    if (receiver) |owner| {
        return receiver_call_is_fallible(calls, options, &.{ .callee = callee, .owner = owner });
    }

    if (context.front.language == .rust) {
        calls.rust_resolver.prepare();

        const called = rust_functions.called_by(&calls.rust_resolver, options.call.rust);
        if (called) |function| return rust_function_is_fallible(calls, function, options.awaited);
        return stdlib_call_is_fallible(context, options.call);
    }

    if (nested_namesake(context, options.call, callee)) |nested| {
        return signature_returns_an_error(context, nested);
    }

    if (context.tables.function_of(callee)) |found| return returns_an_error(context, found);
    return stdlib_call_is_fallible(context, options.call);
}

fn receiver_call_is_fallible(
    calls: *Calls,
    options: *const CallQuery,
    method: *const struct { callee: []const u8, owner: View },
) bool {
    const context = calls.context;
    const tables = context.tables;

    assert(options.call.category() == .call);
    assert(method.owner.span().end() <= context.source.len);

    if (tables.receiver_type_of(&.{ .node = options.node, .receiver = method.owner })) |held| {
        if (tables.method_of(&.{ .held = held, .name = method.callee })) |found| {
            const view = context.view(found.node);
            if (view != .rust) return signature_returns_an_error(context, view);

            calls.rust_resolver.prepare();

            return rust_function_is_fallible(calls, view.rust, options.awaited);
        }

        if (context.front.language != .rust) {
            if (safety.member_signature_of(context, &.{
                .callee = method.callee,
                .owner = held,
            })) |signature| {
                return result_spells_an_error(context, signature);
            }
        }
    }

    if (stdlib_call_is_fallible(context, options.call)) return true;

    if (context.front.language == .rust) {
        return rust_method_is_fallible(calls, options, method.callee);
    }

    if (!scan.word_listed(context.conventions.error_returning_methods, method.callee)) return false;
    return !names_an_import(context, context.span_text(method.owner.span()));
}

fn stdlib_call_is_fallible(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    if (context.conventions.error_returning_names.len == 0) return false;

    const written = stdlib_call_name(context, call) orelse return false;
    if (written.len == 0) return false;

    return stdlib_name_is_fallible(context, written);
}

fn stdlib_call_name(context: *const Context, call: View) ?[]const u8 {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    return switch (context.front.language) {
        .rust => rust_stdlib_call_name(context, call.rust),
        .odin => odin_stdlib_call_name(context, call),
        .go => go_stdlib_call_name(context, call),
        else => null,
    };
}

fn rust_stdlib_call_name(context: *const Context, call: scylla.rust.View) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(call.index() < call.tree.count());

    if (call.kind() != .expr_call) return null;

    const held = call.as_call() orelse return null;
    const callee = held.callee() orelse return null;
    if (callee.kind() != .expr_path) return null;

    const raw = scan.trim_ascii(callee.text(context.source));
    const generic = std.mem.find(u8, raw, "::<") orelse raw.len;
    return scan.trim_ascii(raw[0..generic]);
}

fn odin_stdlib_call_name(context: *const Context, call: View) ?[]const u8 {
    assert(context.front.language == .odin);
    assert(call.category() == .call);

    if (safety.odin_qualified_call_name(context, call)) |qualified| return qualified;

    const held = call.as_call() orelse return null;
    if (held.receiver() != null) return null;
    return callee_leaf(context, call);
}

fn go_stdlib_call_name(context: *const Context, call: View) ?[]const u8 {
    assert(context.front.language == .go);
    assert(call.category() == .call);

    const held = call.as_call() orelse return null;
    const receiver = held.receiver() orelse return callee_leaf(context, call);
    const named = held.name_token() orelse return null;
    var count: u32 = 0;

    for (context.tokens_in(receiver.span())) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind != .identifier) return null;

        count += 1;
    }

    if (count != 1) return null;

    const start = receiver.span().offset;
    const end = context.front_token(named).end();
    if (start >= end) return null;
    if (end > context.source.len) return null;
    return scan.trim_ascii(context.source[start..end]);
}

fn stdlib_name_is_fallible(context: *const Context, raw: []const u8) bool {
    assert(raw.len > 0);
    assert(raw.len <= context.source.len);

    const names = context.conventions.error_returning_names;
    if (names.len == 0) return false;

    const trimmed = if (std.mem.startsWith(u8, raw, "::")) raw[2..] else raw;
    if (trimmed.len == 0) return false;
    if (scan.word_listed(names, trimmed)) return true;

    const separator: []const u8 = if (context.front.language == .rust) "::" else ".";
    var buffer: [safety.import_path_max]u8 = undefined;

    const qualified = safety.import_fact_qualified_name(
        context,
        &.{ .separator = separator, .written = trimmed },
        &buffer,
    ) orelse return false;

    return scan.word_listed(names, qualified);
}

fn zig_call_is_fallible(
    context: *const Context,
    call: View,
    receiver: ?View,
    callee: []const u8,
) ?bool {
    assert(context.front.language == .zig);
    assert(call.category() == .call);
    if (receiver) |owner| assert(owner.span().end() <= context.source.len);
    assert(callee.len <= context.source.len);

    const bindings = context.front.bindings();

    if (receiver) |owner| {
        if (zig_scoped_method_view(context, owner, callee)) |method| {
            return signature_returns_an_error(context, method);
        }

        return null;
    }

    const held = call.as_call() orelse return false;
    const named = held.name_token() orelse return false;
    const binding_index = binding_index_at(context, context.front_token(named).span()) orelse {
        return false;
    };

    const binding = bindings.at(binding_index);

    if (binding.class == .function) {
        if (binding.node < context.front.node_count()) {
            return signature_returns_an_error(context, context.view(binding.node));
        }
    }

    if (binding.class == .constant) return null;
    return false;
}

fn zig_scoped_method_view(context: *const Context, owner: View, callee: []const u8) ?View {
    assert(context.front.language == .zig);
    assert(owner.span().end() <= context.source.len);
    assert(callee.len <= context.source.len);

    if (callee.len == 0) return null;

    const owner_tokens = context.tokens_in(owner.span());
    if (owner_tokens.len != 1) return null;
    if (owner_tokens[0].kind != .identifier) return null;

    const container = zig_container_of_name(context, owner_tokens[0].span()) orelse return null;

    return zig_container_member(context, container, callee);
}

fn zig_container_of_name(context: *const Context, name_span: Span) ?View {
    assert(context.front.language == .zig);
    assert(name_span.end() <= context.source.len);

    var current = name_span;

    for (0..4) |_| {
        const binding_index = binding_index_at(context, current) orelse return null;
        const binding = context.front.bindings().at(binding_index);
        if (binding.node >= context.front.node_count()) return null;

        const node = context.view(binding.node);
        if (node.category() == .@"struct") return node;

        if (node.as_declaration()) |declaration| {
            if (declaration.value()) |value| {
                if (value.category() == .@"struct") return value;

                if (zig_type_identifier_span(context, value.span())) |next| {
                    current = next;
                    continue;
                }
            }

            if (declaration.type_of()) |spelled| {
                if (zig_type_identifier_span(context, spelled.span())) |next| {
                    current = next;
                    continue;
                }
            }

            return null;
        }

        const spelled = node.type_of() orelse return null;
        current = zig_type_identifier_span(context, spelled.span()) orelse return null;
    }

    return null;
}

fn zig_type_identifier_span(context: *const Context, span: Span) ?Span {
    assert(context.front.language == .zig);
    assert(span.end() <= context.source.len);

    for (context.tokens_in(span)) |token| {
        if (token.kind == .identifier) {
            if (scan.word_in(&return_qualifiers, context.text(token))) continue;

            return token.span();
        }
    }

    return null;
}

fn zig_container_member(context: *const Context, container: View, callee: []const u8) ?View {
    assert(container.category() == .@"struct");
    assert(callee.len > 0);

    const held = container.as_container() orelse return null;
    var members = held.members();

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;
        const function = member.as_function() orelse continue;
        const named = function.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(named), callee)) return member;
    }

    return null;
}

fn binding_index_at(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(span) orelse return null;
    const reference = bindings.reference_at(reference_index);

    assert(reference_index < bindings.reference_count());

    return switch (reference.resolution) {
        .bound => |held| if (held < bindings.count()) held else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn zig_operand_read_later(
    context: *const Context,
    options: struct { after_end: u32, index: u32 },
) bool {
    assert(options.index < context.tokens.len);
    assert(options.after_end < context.tokens.len);

    if (context.front.language != .zig) return false;

    const operand = zig_swallow_operand(context, options.index) orelse return false;
    const function = context.function_at(context.tokens[options.index].offset) orelse return false;
    const fn_end = safety.span_end(context, function.span());
    const scan_start = @min(options.after_end + 1, fn_end);
    const operand_binding = binding_index_at(context, context.tokens[operand.start].span());
    const base_depth = context.pairs.depth_of(options.index);

    for (scan_start..fn_end) |position| {
        const cursor: u32 = @intCast(position);
        const match_end = zig_operand_match(context, cursor, operand) orelse continue;

        if (operand_binding) |expected| {
            if (binding_index_at(context, context.tokens[cursor].span())) |actual| {
                if (actual != expected) continue;
            }
        }

        if (assigns_at(context, significant_after(context, match_end))) {
            if (context.pairs.depth_of(cursor) <= base_depth) return false;

            continue;
        }

        if (zig_operand_used_at(context, .{ .end = match_end, .start = cursor })) return true;
    }

    return false;
}

fn zig_swallow_operand(context: *const Context, index: u32) ?Operand {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    if (token.is_keyword(.except)) {
        const end = context.significant_before(index) orelse return null;

        return zig_dotted_name_ending(context, end);
    }

    if (!token.is_keyword(.branch_else)) return null;

    var cursor = index;

    for (0..operand_scan_max) |_| {
        cursor = context.significant_before(cursor) orelse return null;

        const held = context.tokens[cursor];

        const closes_group = closes_group: {
            if (held.kind == .block_end) break :closes_group true;

            break :closes_group held.is_punctuation(.bracket_close);
        };

        if (closes_group) {
            cursor = context.pairs.open_of(cursor) orelse return null;
            continue;
        }

        if (held.is_punctuation(.paren_close)) {
            const open = context.pairs.open_of(cursor) orelse return null;
            const before = context.significant_before(open) orelse return null;

            if (text_is(context, before, if_word)) {
                return zig_dotted_name_between(context, .{ .first = open + 1, .limit = cursor });
            }

            cursor = open;
            continue;
        }

        if (held.kind == .block_start) return null;
        if (held.is_punctuation(.semicolon)) return null;
    }

    return null;
}

fn zig_dotted_name_ending(context: *const Context, end: u32) ?Operand {
    assert(context.front.language == .zig);
    assert(end < context.tokens.len);

    const tokens = context.tokens;
    if (tokens[end].kind != .identifier) return null;

    var start = end;

    for (0..safety.call_head_max) |_| {
        const dot = context.significant_before(start) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) break;

        const previous = context.significant_before(dot) orelse return null;
        if (tokens[previous].kind != .identifier) return null;

        start = previous;
    }

    if (context.significant_before(start)) |before| {
        const held = tokens[before];
        if (held.is_punctuation(.dot)) return null;
        if (held.is_punctuation(.paren_close)) return null;
        if (held.is_punctuation(.bracket_close)) return null;
    }

    return .{ .end = end, .start = start };
}

fn zig_dotted_name_between(
    context: *const Context,
    options: struct { first: u32, limit: u32 },
) ?Operand {
    assert(context.front.language == .zig);
    assert(options.first <= options.limit);
    assert(options.limit <= context.tokens.len);

    const start = significant_from(context, .{ .index = options.first, .limit = options.limit });
    if (start >= options.limit) return null;
    if (context.tokens[start].kind != .identifier) return null;

    var last = start;

    for (0..safety.call_head_max) |_| {
        const next = significant_from(context, .{ .index = last + 1, .limit = options.limit });
        if (next >= options.limit) return .{ .end = last, .start = start };
        if (!context.tokens[next].is_punctuation(.dot)) return null;

        const field = significant_from(context, .{ .index = next + 1, .limit = options.limit });
        if (field >= options.limit) return null;
        if (context.tokens[field].kind != .identifier) return null;

        last = field;
    }

    return null;
}

fn zig_operand_match(context: *const Context, cursor: u32, operand: Operand) ?u32 {
    assert(cursor < context.tokens.len);
    assert(operand.start <= operand.end);

    const tokens = context.tokens;

    if (tokens[cursor].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(tokens[cursor]), context.text(tokens[operand.start]))) {
        return null;
    }

    if (cursor > 0) {
        if (tokens[cursor - 1].is_punctuation(.dot)) return null;
    }

    var expected = operand.start;
    var actual = cursor;

    for (0..safety.call_head_max) |_| {
        if (expected == operand.end) break;

        expected = significant_after(context, expected);
        actual = significant_after(context, actual);

        if (expected > operand.end) return null;
        if (actual >= tokens.len) return null;
        if (!tokens[expected].is_punctuation(.dot)) return null;
        if (!tokens[actual].is_punctuation(.dot)) return null;

        expected = significant_after(context, expected);
        actual = significant_after(context, actual);

        if (expected > operand.end) return null;
        if (actual >= tokens.len) return null;
        if (tokens[actual].kind != .identifier) return null;
        if (!std.mem.eql(u8, context.text(tokens[actual]), context.text(tokens[expected]))) {
            return null;
        }
    }

    if (expected != operand.end) return null;

    const after = significant_after(context, actual);
    if (after < tokens.len) {
        if (tokens[after].is_punctuation(.dot)) return null;
        if (tokens[after].is_punctuation(.paren_open)) return null;
    }

    return actual;
}

fn zig_operand_used_at(context: *const Context, operand: Operand) bool {
    assert(operand.start <= operand.end);
    assert(operand.end < context.tokens.len);

    const offset = context.tokens[operand.start].offset;

    if (context.inside(.@"return", offset)) return true;

    var around = context.front.enclosing(.call, offset);

    for (0..context.front.node_count()) |_| {
        const call = around orelse break;
        if (is_past_the_callee(call, offset)) return true;

        around = call.ancestor_of(.call);
    }

    return zig_handled_in_if_else(context, operand);
}

fn is_past_the_callee(call: View, offset: u32) bool {
    assert(call.category() == .call);
    assert(call.span().contains(offset));

    const held = call.as_call() orelse return false;
    const callee = held.callee() orelse return false;

    return offset > callee.span().end();
}

fn zig_handled_in_if_else(context: *const Context, operand: Operand) bool {
    assert(operand.start <= operand.end);
    assert(operand.end < context.tokens.len);

    const open = context.significant_before(operand.start) orelse return false;
    if (!punctuation_is(context, open, .paren_open)) return false;

    const before = context.significant_before(open) orelse return false;
    if (!text_is(context, before, if_word)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (significant_after(context, operand.end) != close) return false;

    var cursor = capture_skip(context, significant_after(context, close)).head;

    for (0..operand_scan_max) |_| {
        if (cursor >= context.tokens.len) return false;

        const token = context.tokens[cursor];

        if (token.is_keyword(.branch_else)) {
            if (!captures(context, cursor + 1)) return false;

            const capture = capture_skip(context, cursor + 1);
            const name = capture.name orelse return false;
            if (std.mem.eql(u8, name, discard_name)) return false;
            if (silent_block_of(context, capture.head, name) != null) return false;
            if (zig_jump_drops_error(context, capture.head) != null) return false;

            if (zig_literal_fallback_end(context, &.{
                .capture = name,
                .start = capture.head,
            }) != null) {
                return false;
            }

            return true;
        }

        const opens_group = opens_group: {
            if (token.kind == .block_start) break :opens_group true;

            break :opens_group token.opens_a_group();
        };

        if (opens_group) {
            const partner = context.pairs.partner_of(cursor) orelse return false;
            cursor = significant_after(context, partner);

            continue;
        }

        if (token.is_punctuation(.semicolon)) return false;
        if (token.kind == .block_end) return false;

        cursor = significant_after(context, cursor);
    }

    return false;
}

fn drop_report(calls: *Calls, sink: *Sink, node: View) void {
    const context = calls.context;

    assert(node.span().end() <= context.source.len);

    const names = context.conventions.error_discard_names;
    if (names.len == 0) return;
    if (node.category() != .call) return;

    const parent = node.parent() orelse return;
    if (!safety.holds_statements(parent)) return;

    const name = node.child_first_of(.name) orelse return;
    const spelled = scan.trim_ascii(context.span_text(name.span()));

    assert(name.category() == .name);

    if (!scan.word_listed(names, spelled)) return;

    const call = node.as_call() orelse return;
    var arguments = call.arguments();
    const argument_first = arguments.next() orelse return;
    const inner = unwrap_call_target(argument_first) orelse return;

    assert(inner.call.category() == .call);

    if (!call_is_fallible(calls, &.{
        .awaited = inner.awaited,
        .call = inner.call,
        .is_bare = false,
        .node = node,
    })) return;

    sink.report(node.span(), "the call's error is dropped; handle it or crash on it by name");
}

fn leaf_name(context: *const Context, span: Span) []const u8 {
    assert(span.end() <= context.source.len);

    var last: []const u8 = "";

    for (context.tokens_in(span)) |token| {
        if (token.kind == .identifier) last = context.text(token);
    }

    assert(last.len <= span.length);

    return last;
}

fn empty_error_branch(context: *const Context, sink: *Sink) void {
    for (context.front.nodes_of(.branch)) |position| {
        const node = context.view(position);
        const block = node.child_first_of(.block) orelse continue;

        const condition = condition_text(context, .{
            .block = block,
            .node = node,
        }) orelse continue;

        const name = checked_error_name(condition) orelse continue;
        const opening = safety.span_start(context, block.span());

        assert(node.category() == .branch);
        assert(name.len > 0);

        if (!block_is_silent(context, &.{ .capture = name, .start = opening })) continue;
        if (follows_an_else(context, block)) continue;
        if (!names_an_error(context, node, &.{ .condition = condition, .name = name })) continue;

        sink.report(node.span(), "the branch catches the error and does nothing with it");
    }
}

fn names_an_error(
    context: *const Context,
    node: View,
    options: *const struct { condition: []const u8, name: []const u8 },
) bool {
    assert(options.name.len > 0);
    assert(node.span().end() <= context.source.len);
    assert(options.name.len < options.condition.len);

    if (std.mem.eql(u8, options.name, error_name)) return true;

    if (bound_in_the_header(&.{ .condition = options.condition, .name = options.name })) {
        return true;
    }

    return bound_from_a_fallible_call(context, node, options.name);
}

fn condition_text(
    context: *const Context,
    options: struct { block: View, node: View },
) ?[]const u8 {
    assert(options.block.span().end() <= context.source.len);
    assert(options.node.span().end() <= context.source.len);

    const first = safety.span_start(context, options.node.span());
    const opening = safety.span_start(context, options.block.span());
    if (opening <= first) return null;
    if (opening >= context.tokens.len) return null;

    var head = first;

    for (context.tokens[first..opening]) |token| {
        if (token.kind != .keyword) break;

        head += 1;
    }

    if (head >= opening) return null;

    const from = context.tokens[head].offset;
    const to = context.tokens[opening].offset;

    assert(head < opening);
    assert(from <= to);

    return context.source[from..to];
}

fn checked_error_name(condition: []const u8) ?[]const u8 {
    assert(condition.len <= std.math.maxInt(u32));

    const semicolon = std.mem.findScalarLast(u8, condition, ';');
    const clause = if (semicolon) |at| condition[at + 1 ..] else condition;
    const at = scan.find(&.{ .haystack = clause, .needle = "!=" }) orelse return null;
    const name = scan.trim_ascii(clause[0..at]);
    const value = scan.trim_ascii(clause[at + 2 ..]);

    assert(at + 2 <= clause.len);

    if (!scan.word_in(&nil_words, value)) return null;
    if (name.len == 0) return null;

    for (name) |byte| {
        if (!scan.is_identifier_part(byte)) return null;
    }

    assert(name.len < condition.len);

    return name;
}

fn bound_in_the_header(
    options: *const struct { condition: []const u8, name: []const u8 },
) bool {
    assert(options.name.len > 0);

    const at = std.mem.findScalarLast(u8, options.condition, ';') orelse return false;

    assert(at < options.condition.len);

    return scan.find_word(&.{ .haystack = options.condition[0..at], .name = options.name });
}

fn bound_from_a_fallible_call(context: *const Context, node: View, name: []const u8) bool {
    assert(node.span().end() <= context.source.len);

    const first = safety.span_start(context, node.span());
    const function = context.function_at(node.span().offset);
    const floor = if (function) |held| safety.span_start(context, held.span()) else 0;

    assert(name.len > 0);

    var index = first;

    for (0..binding_scan_max) |_| {
        if (index <= floor) return false;

        index -= 1;

        const token = context.tokens[index];
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (!assigns_at(context, index + 1)) continue;

        assert(index < first);

        if (index > 0) {
            if (context.tokens[index - 1].is_punctuation(.comma)) return true;
        }

        return right_hand_call_is_fallible(context, index + 2);
    }

    return false;
}

fn right_hand_call_is_fallible(context: *const Context, start: u32) bool {
    assert(start <= context.tokens.len);

    const end: u32 = @intCast(@min(start + safety.call_head_max, context.tokens.len));

    assert(start >= 2);
    assert(end <= context.tokens.len);

    if (start >= end) return false;

    for (context.tokens[start..end], start..) |token, offset| {
        if (token.is_punctuation(.paren_open)) return callee_is_fallible(context, @intCast(offset));
    }

    return false;
}

fn follows_an_else(context: *const Context, block: View) bool {
    assert(block.span().end() <= context.source.len);

    const after = safety.span_end(context, block.span());

    assert(block.category() == .block);

    if (after >= context.tokens.len) return false;

    assert(context.tokens[after].offset >= block.span().end());

    return context.tokens[after].is_keyword(.branch_else);
}

fn assigns_at(context: *const Context, index: u32) bool {
    if (index >= context.tokens.len) return false;

    const token = context.tokens[index];
    const assigns = token.is_punctuation(.assign) or token.is_punctuation(.assign_declare);

    if (assigns) assert(token.kind == .punctuation);

    return assigns;
}

fn closes_a_block(context: *const Context, index: u32) bool {
    if (index >= context.tokens.len) return false;

    const token = context.tokens[index];
    const closes = token.kind == .block_end;

    if (closes) assert(!token.opens_a_group_or_block());

    return closes;
}

fn punctuation_is(context: *const Context, index: u32, wanted: Token.Punctuation) bool {
    assert(wanted != .other);

    if (index >= context.tokens.len) return false;

    const token = context.tokens[index];
    const held = token.is_punctuation(wanted);

    if (held) assert(token.kind == .punctuation);

    return held;
}

fn text_is(context: *const Context, index: u32, wanted: []const u8) bool {
    assert(wanted.len > 0);

    if (index >= context.tokens.len) return false;

    const token = context.tokens[index];
    const equal = std.mem.eql(u8, context.text(token), wanted);

    if (equal) assert(token.length == wanted.len);

    return equal;
}

fn text_of(context: *const Context, index: u32) []const u8 {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    return text;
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

test "an underscore named binding is a discard" {
    const source = "struct Error;\n\nfn step(mode: u8) -> Result<(), Error> {\n    " ++
        "assert!(mode < 8);\n\n    Ok(())\n}\n\nfn run(mode: u8) {\n    let " ++
        "_outcome = step(mode);\n}\n";

    try expect_count(.rust, source, 1);
}

test "a named binding is not a discard" {
    const source = "struct Error;\n\nfn step(mode: u8) -> Result<(), Error> {\n    " ++
        "assert!(mode < 8);\n\n    Ok(())\n}\n\nfn run(mode: u8) {\n    let " ++
        "outcome = step(mode);\n\n    assert!(outcome.is_ok());\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a dropped fallible call is reported" {
    const source = "struct Error;\n\nfn step(mode: u8) -> Result<(), Error> {\n    " ++
        "assert!(mode < 8);\n\n    Ok(())\n}\n\nfn run(mode: u8) {\n    " ++
        "drop(step(mode));\n}\n";

    try expect_count(.rust, source, 1);
}

test "a dropped infallible call is quiet" {
    const source = "fn step(mode: u8) -> u8 {\n    assert!(mode < 8);\n\n    mode\n}\n\n" ++
        "fn run(mode: u8) {\n    drop(step(mode));\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a forgotten fallible call is reported" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() {\n    " ++
        "std::mem::forget(load());\n}\n";

    try expect_count(.rust, source, 1);
}

test "a default over a local fallible call is reported" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() -> u32 {\n    " ++
        "let value = load().unwrap_or(0);\n\n    value\n}\n";

    try expect_count(.rust, source, 1);
}

test "a default after a propagated error is quiet" {
    const source = "fn load() -> Result<Option<u32>, u32> {\n    Ok(None)\n}\n\nfn run() -> " ++
        "Result<u32, u32> {\n    let value = load()?.unwrap_or(0);\n    let " ++
        "named = load()?.ok_or_else(|| 1)?;\n\n    Ok(value + named)\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a fallback that only crashes is a crash by name" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() -> u32 {\n    " ++
        "let a = load().unwrap_or_else(|_| panic!(\"no value\"));\n    " ++
        "let b = load().unwrap_or_else(move |err| {\n        unreachable!(\"{err}\");\n" ++
        "    });\n\n    a + b\n}\n";

    const hidden = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() -> u32 {\n    " ++
        "let a = load().unwrap_or_else(|_| 0);\n    let b = load().unwrap_or_else(|_| {\n" ++
        "        log();\n        panic!(\"no value\")\n    });\n\n    a + b\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, hidden, 2);
}

test "a fallback that reads the error it receives handles it by name" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\n" ++
        "fn run(seen: &mut Vec<u32>) -> u32 {\n" ++
        "    let a = load().unwrap_or_else(|err| {\n" ++
        "        seen.push(err);\n        0\n    });\n" ++
        "    let b = load().unwrap_or_else(|err| {\n" ++
        "        eprintln!(\"{err:?}\");\n        0\n    });\n" ++
        "\n    a + b\n}\n";

    const hidden = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() -> u32 {\n" ++
        "    let a = load().unwrap_or_else(|err| 0);\n" ++
        "    let b = load().unwrap_or_else(|err| {\n" ++
        "        eprintln!(\"{{err}}\");\n        0\n    });\n" ++
        "    let c = load().unwrap_or_else(|_err| {\n" ++
        "        eprintln!(\"{_err}\");\n        0\n    });\n" ++
        "\n    a + b + c\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, hidden, 3);
}

test "an ok_or converts an absence unless its receiver drops an error" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\n" ++
        "fn run() -> Result<u32, u32> {\n" ++
        "    let a = load().ok_or_else(|| 2)?;\n    let b = load().ok().ok_or(2)?;\n\n" ++
        "    Ok(a + b)\n}\n";

    try expect_count(.rust, source, 1);
}

test "a default over an unknown call is quiet" {
    const source = "fn run() -> u32 {\n    let value = std::env::var(\"X\").map(|held| " ++
        "held.len()).unwrap_or(0);\n\n    value\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a discarded ok chain is reported" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() {\n    " ++
        "let _loaded = load().ok();\n}\n";

    try expect_count(.rust, source, 1);
}

test "a dropped ok on a fallible call is reported" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() {\n    " ++
        "load().ok();\n    load().err();\n}\n";

    try expect_count(.rust, source, 2);
}

test "a dropped ok on a named result is reported" {
    const source = "fn run(held: Result<u32, u32>, pair: Pair) {\n    held.ok();\n" ++
        "    pair.outcome.err();\n}\n";

    try expect_count(.rust, source, 2);
}

test "a free function named ok drops no error" {
    const source = "fn ok(text: &str) {\n    assert!(!text.is_empty());\n}\n\nfn run() {\n" ++
        "    ok(\"unix\");\n    err(\"windows\");\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an empty error arm is reported" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() {\n    " ++
        "match load() {\n        Ok(value) => assert!(value > 0),\n        " ++
        "Err(_) => {}\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a unit error arm is reported" {
    const source = "fn run(held: Result<u32, u32>) {\n    match held {\n        Ok(_) => " ++
        "{}\n        Err(_) => (),\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "an error arm that names its variant handles that error by name" {
    const source = "fn run(held: Result<u32, Error>) {\n    match held {\n        Ok(_) => {}\n" ++
        "        Err(Error::Omit) => (),\n        Err(error) => {}\n    }\n    " ++
        "if let Err(Error::Empty) = held {}\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 5, 9 }});
}

test "a handled error arm is quiet" {
    const source = "fn run(held: Result<u32, u32>) {\n    match held {\n        Ok(_) => " ++
        "{}\n        Err(error) => panic!(\"{error}\"),\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an empty if let err body is reported" {
    const source = "fn load() -> Result<u32, u32> {\n    Ok(1)\n}\n\nfn run() {\n    " ++
        "if let Err(_) = load() {}\n}\n";

    try expect_count(.rust, source, 1);
}

test "a bare fallible call statement is reported" {
    const source = "package p\n\nfunc load() error {\n\treturn nil\n}\n\nfunc run() {\n\t" ++
        "load()\n\tdefer load()\n\tgo load()\n}\n";

    try expect_count(.go, source, 3);
}

test "a macro sharing a fallible function's name is no call of it" {
    const source = "fn load() -> Result<u32, Error> {\n    Ok(1)\n}\n\nfn run() {\n" ++
        "    macro_rules! load {\n        () => {};\n    }\n\n    load!();\n    load();\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 11, 5 }});
}

test "a bare call reaches no method of the same name" {
    const source = "struct Command;\n\nimpl Command {\n" ++
        "    fn write_help(&mut self) -> Result<u32, Error> {\n        Ok(1)\n    }\n\n" ++
        "    fn print(&mut self) {\n        write_help(self);\n        self.write_help();\n" ++
        "    }\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 10, 9 }});
}

test "a call through another module reaches no namesake in the file" {
    const source = "pub fn find(at: usize) -> Result<usize, Error> {\n    Ok(at)\n}\n\n" ++
        "fn scan(at: usize) -> usize {\n    accel::find(at).unwrap_or(0)\n}\n\n" ++
        "fn step(at: usize) {\n    super::find(at);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a call through this module or an inline module still reaches the file" {
    const source = "pub fn find(at: usize) -> Result<usize, Error> {\n    Ok(at)\n}\n\n" ++
        "mod inner {\n    pub fn find(at: usize) -> Result<usize, Error> {\n        Ok(at)\n" ++
        "    }\n}\n\nfn scan(at: usize) -> usize {\n    self::find(at).unwrap_or(0) + " ++
        "inner::find(at).unwrap_or(0)\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
}

test "an immediately invoked literal has no namesake to reach" {
    const source = "package p\n\nfunc run() {\n\tfunc() {\n\t\twork()\n\t}()\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a call reaches the nested function that shadows a namesake" {
    const source = "fn parse(text: &str) -> Result<u32, Error> {\n    Ok(1)\n}\n\n" ++
        "fn check() {\n    fn parse(size: usize, ok: bool) {\n        work(size, ok);\n    }\n\n" ++
        "    parse(1, true);\n}\n";

    const outside = "fn parse(text: &str) -> Result<u32, Error> {\n    Ok(1)\n}\n\n" ++
        "fn check() {\n    parse(\"a\");\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, outside, 1);
}

test "a deferred close is reported" {
    try expect_count(.go, "package p\n\nfunc run(f *os.File) {\n\tdefer f.Close()\n}\n", 1);
}

test "a listed method is judged by the file's own method of the receiver's type" {
    const source = "package p\n\nimport (\n\t\"io\"\n\t\"os\"\n)\n\n" ++
        "type trackingWriter struct {\n\tinner io.Writer\n}\n\ntype wrapped struct {\n" ++
        "\t*os.File\n}\n\nfunc newTrackingWriter(w io.Writer) *trackingWriter {\n" ++
        "\treturn &trackingWriter{inner: w}\n}\n\nfunc (t *trackingWriter) Flush() {}\n\n" ++
        "func (t *trackingWriter) Close() error {\n\treturn nil\n}\n\nfunc run(w io.Writer) {\n" ++
        "\tout := newTrackingWriter(w)\n\tvar direct trackingWriter\n\tvar held wrapped\n" ++
        "\tout.Flush()\n\tdirect.Flush()\n\tout.Close()\n\theld.Close()\n}\n";

    try testing.expect_anchors(@This(), .go, source, &.{ .{ 32, 2 }, .{ 33, 2 } });
}

test "a listed method is judged by the signature the file's own type spells for it" {
    const source = "package p\n\nimport \"io\"\n\ntype flusher interface {\n\tFlush()\n" ++
        "\tClose() error\n}\n\ntype closer interface {\n\tio.Closer\n}\n\n" ++
        "type hooks struct {\n\tSync func()\n}\n\nfunc run(f flusher, h hooks, c closer) {\n" ++
        "\tf.Flush()\n\tf.Close()\n\th.Sync()\n\tc.Close()\n\tvar g flusher\n\tg.Flush()\n}\n";

    try testing.expect_anchors(@This(), .go, source, &.{ .{ 20, 2 }, .{ 22, 2 } });
}

test "a discarded last result is reported" {
    const source = "package p\n\nfunc pair() (int, error) {\n\treturn 1, nil\n}\n\nfunc " ++
        "run() {\n\tx, _ := pair()\n\t_, _ = pair()\n\tassert(x > 0)\n}\n";

    try expect_count(.go, source, 2);
}

test "a bound last result is quiet" {
    const source = "package p\n\nfunc pair() (int, error) {\n\treturn 1, nil\n}\n\nfunc " ++
        "run() error {\n\t_, err := pair()\n\n\treturn err\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "an empty init statement error branch is reported" {
    const source = "package p\n\nfunc run() {\n\tif err := load(); err != nil {\n\t}\n}\n";

    try expect_count(.go, source, 1);
}

test "an empty branch on a renamed error is reported" {
    const source = "package p\n\nfunc load() error {\n\treturn nil\n}\n\nfunc run() {\n\t" ++
        "failure := load()\n\tif failure != nil {\n\t}\n}\n";

    try expect_count(.go, source, 1);
}

test "an empty branch on a pointer is quiet" {
    const source = "package p\n\nfunc find() *int {\n\treturn nil\n}\n\nfunc run() {\n\t" ++
        "held := find()\n\tif held != nil {\n\t}\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a zig catch with a discarded capture is reported" {
    const source = "fn run() void {\n    load() catch |_| {};\n    load() catch |err| {\n" ++
        "        _ = err;\n    };\n}\n";

    try expect_count(.zig, source, 2);
}

test "a zig catch that logs is quiet" {
    const source = "fn run() void {\n    load() catch |err| {\n        std.log.err(\"{}\", " ++
        ".{err});\n    };\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an empty zig else capture is reported" {
    const source = "fn run() void {\n    if (load()) |value| {\n        use(value);\n    } " ++
        "else |_| {}\n}\n";

    try expect_count(.zig, source, 1);
}

test "a zig catch inside errdefer is reported" {
    const source = "fn run() !void {\n    errdefer close() catch {};\n    try open();\n}\n";

    try expect_count(.zig, source, 1);
}

test "a commented catch is still reported" {
    const source = "fn run() void {\n    // the failure is benign\n    load() catch {}; // " ++
        "nothing to do\n}\n";

    try expect_count(.zig, source, 1);
}

test "a catch under a comment that names the error is quiet" {
    const source = "fn run() void {\n    start();\n    // The error from load() is ignored, " ++
        "since the next\n    // tick retries it.\n    load() catch {};\n    // Errors only " ++
        "mean the file is gone.\n    defer remove() catch {};\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a catch the comment above does not explain is reported" {
    const below = "fn run() void {\n    load() catch {};\n    // the error is ignored\n}\n";
    const separated = "fn run() void {\n    // the error is ignored\n\n    load() catch {};\n}\n";
    const inline_comment = "fn run() void {\n    load() catch {}; // the error is ignored\n}\n";
    const unrelated = "fn run() void {\n    // Flush before returning.\n    flush() catch {};\n}\n";
    const directive = "fn run() void {\n    // tigerstyle-ignore: TS012\n    load() catch {};\n}\n";

    const trailing = "fn run() void {\n    start(); // the error is ignored\n" ++
        "    load() catch {};\n}\n";

    const deferred_handling = "fn run() void {\n    // TODO: handle the error.\n" ++
        "    // The error is ignored for now.\n    load() catch {};\n}\n";

    try expect_count(.zig, below, 1);
    try expect_count(.zig, separated, 1);
    try expect_count(.zig, inline_comment, 1);
    try expect_count(.zig, unrelated, 1);
    try expect_count(.zig, directive, 1);
    try expect_count(.zig, trailing, 1);
    try expect_count(.zig, deferred_handling, 1);
}

test "an empty promise handler is reported" {
    const source = "function run(promise) {\n    promise.catch(() => {});\n    " ++
        "promise.then(ok, () => {});\n    promise.catch(function () {});\n}\n";

    try expect_count(.javascript, source, 3);
}

test "a promise handler that reports is quiet" {
    const source = "function run(promise) {\n    promise.catch((error) => {\n        " ++
        "report(error);\n    });\n    promise.then(ok);\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "an odin error typed result is fallible" {
    const source = "package p\n\nload :: proc() -> Error {\n    return nil\n}\n\nrun :: " ++
        "proc() {\n    _ = load()\n    load()\n}\n";

    try expect_count(.odin, source, 2);
}

test "an odin literal fallback is reported" {
    const source = "package p\n\npair :: proc() -> (int, bool) {\n    return 1, true\n}\n\n" ++
        "run :: proc() -> int {\n    value := pair() or_else 0\n\n    return " ++
        "value\n}\n";

    try expect_count(.odin, source, 1);
}

test "an empty odin none branch is reported" {
    const source = "package p\n\nload :: proc() -> Error {\n    return nil\n}\n\nrun :: " ++
        "proc() {\n    failure := load()\n    if failure != .None {\n    }\n}\n";

    try expect_count(.odin, source, 1);
}

test "a zig literal fallback is reported" {
    const source = "fn load() !u32 {\n    return 1;\n}\n\n" ++
        "fn check() !bool {\n    return true;\n}\n\n" ++
        "pub fn literals() u32 {\n    const n = load() catch 0;\n" ++
        "    const m: ?u32 = load() catch null;\n    const ok = check() catch false;\n" ++
        "    const k = load() catch |_| 0;\n    _ = m;\n    _ = ok;\n    return n + k;\n}\n";

    try testing.expect_spans(@This(), .zig, source, &.{
        .{ 111, 125 },
        .{ 147, 164 },
        .{ 181, 200 },
        .{ 216, 234 },
    });
}

test "a zig fallback that crashes or propagates is quiet while a foreign literal reports" {
    const quiet = "const std = @import(\"std\");\n\nfn load() !u32 {\n    return 1;\n}\n\n" ++
        "pub fn named() !u32 {\n    const a = load() catch unreachable;\n" ++
        "    const b = load() catch |err| return err;\n" ++
        "    // The error from parseInt is ignored.\n" ++
        "    const c = std.fmt.parseInt(u32, \"1\", 10) catch 0;\n    return a + b + c;\n}\n";

    const foreign = "const std = @import(\"std\");\n\n" ++
        "pub fn parsed(text: []const u8, result: anyerror!u32) u32 {\n" ++
        "    const a = std.fmt.parseInt(u32, text, 10) catch 0;\n" ++
        "    const b = result catch 0;\n    return a + b;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, foreign, 2);
}

test "a zig catch jump that drops the error is reported" {
    const dropped = "fn save() !void {}\nfn load() !u32 {\n    return 1;\n}\n\n" ++
        "pub fn void_jumps(items: []const u32) void {\n    save() catch return;\n" ++
        "    for (items) |_| {\n        save() catch continue;\n        save() catch break;\n" ++
        "    }\n    save() catch |err| {\n        _ = err;\n        return;\n    };\n}\n\n" ++
        "pub fn value_jumps() ?u32 {\n    const a = load() catch return null;\n" ++
        "    const b = load() catch return 0;\n    return a + b;\n}\n";

    const kept = "fn save() !void {}\nfn load() !u32 {\n    return 1;\n}\n\n" ++
        "pub fn handled(items: []const u32) !u32 {\n    // The error is ignored.\n" ++
        "    save() catch return;\n    const a = load() catch return error.Failed;\n" ++
        "    const b = load() catch |err| return err;\n    for (items) |_| {\n" ++
        "        save() catch |err| {\n            std.log.err(\"{}\", .{err});\n" ++
        "            return err;\n        };\n    }\n    return a + b;\n}\n";

    try expect_count(.zig, dropped, 6);
    try testing.expect_quiet(@This(), .zig, kept);
}

test "a zig compound literal fallback or else fallback or switch prong is reported" {
    const fallbacks = "fn load() !i32 {\n    return 1;\n}\n\nfn tag() !enum { none, one } {\n" ++
        "    return .one;\n}\n\nfn slice() ![]const u8 {\n    return \"a\";\n}\n\n" ++
        "pub fn run() void {\n    const a = load() catch -1;\n    const b = load() catch (0);\n" ++
        "    const c = tag() catch .none;\n    const d: []const u8 = slice() catch &.{};\n" ++
        "    const e = load() catch @as(i32, 0);\n" ++
        "    const f = if (load()) |value| value else |_| 0;\n" ++
        "    _ = .{ a, b, c, d, e, f };\n}\n";

    const prongs = "fn store() !u32 {\n    return 1;\n}\n\n" ++
        "pub fn switched(items: []const u32) void {\n" ++
        "    const a = store() catch |err| switch (err) {\n        else => 0,\n    };\n" ++
        "    _ = a;\n    _ = store() catch |err| switch (err) {\n        else => return,\n" ++
        "    };\n    for (items) |_| {\n        _ = store() catch |err| switch (err) {\n" ++
        "            else => continue,\n        };\n    }\n}\n";

    const quiet = "fn load() !i32 {\n    return 1;\n}\n\n" ++
        "pub fn computed(fallback: i32) i32 {\n    const a = load() catch (0 + fallback);\n" ++
        "    const b = load() catch @as(i32, fallback);\n    return a + b;\n}\n";

    try expect_count(.zig, fallbacks, 6);
    try expect_count(.zig, prongs, 3);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a zig error switch sharing its catch block with other statements still reports" {
    const dropped = "fn store() !void {}\n\npub fn run(items: []const u32) void {\n" ++
        "    var count: u32 = 0;\n    for (items) |_| {\n        store() catch |err| {\n" ++
        "            switch (err) {\n                error.Full => count += 1,\n" ++
        "                else => {},\n            }\n            continue;\n        };\n" ++
        "    }\n}\n";

    const logged = "fn store() !void {}\n\npub fn run() void {\n    store() catch |err| {\n" ++
        "        std.log.err(\"{}\", .{err});\n        switch (err) {\n" ++
        "            error.Full => {},\n            else => {},\n        }\n    };\n}\n";

    try expect_count(.zig, dropped, 1);
    try testing.expect_quiet(@This(), .zig, logged);
}

test "a zig catch after a struct literal anchors at the call for explanation" {
    const explained = "fn run() void {\n    // The error from print is ignored.\n" ++
        "    print(.{}, 1) catch {};\n    // The error from multiline print is ignored.\n" ++
        "    print(\n        .{ .a = 1 },\n        1,\n    ) catch {};\n}\n";

    const unexplained = "fn run() void {\n    print(.{}, 1) catch {};\n}\n";

    try testing.expect_quiet(@This(), .zig, explained);
    try testing.expect_anchors(@This(), .zig, unexplained, &.{.{ 2, 5 }});
}

test "a zig leading underscore variable is not a discard binding" {
    const source = "fn load() !u32 {\n    return 1;\n}\n\nconst Holder = struct {\n" ++
        "    _value: !u32,\n};\n\npub fn run(holder: *Holder) void {\n" ++
        "    const _result = load();\n    holder._value = load();\n    _ = _result;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig call resolves to its in-scope function or struct method" {
    const bare = "const Loader = struct {\n    fn step() !void {}\n};\n\n" ++
        "fn step(deep: bool) u32 {\n    return if (deep) 1 else 0;\n}\n\n" ++
        "pub fn run() void {\n    _ = step(true);\n}\n";

    const scoped = "test \"first\" {\n    const S = struct {\n        fn step() !void {}\n" ++
        "    };\n    _ = S;\n}\n\ntest \"second\" {\n    const S = struct {\n" ++
        "        fn step() u32 {\n            return 1;\n        }\n    };\n" ++
        "    _ = S.step();\n}\n";

    try testing.expect_quiet(@This(), .zig, bare);
    try testing.expect_quiet(@This(), .zig, scoped);
}

test "a zig comptime selected return type or function pointer is not fallible" {
    const source = "fn pick(data: anytype) switch (@TypeOf(data)) {\n" ++
        "    []u8 => usize,\n    else => error{Bad}!usize,\n} {\n    return 0;\n}\n\n" ++
        "fn handler() *const fn () error{Bad}!void {\n    return undefined;\n}\n\n" ++
        "fn maybe_handler() ?*const fn () !void {\n    return null;\n}\n\n" ++
        "pub fn run(buf: []u8) void {\n    _ = pick(buf);\n    _ = handler();\n" ++
        "    _ = maybe_handler();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig error union read later as an argument or return is quiet" {
    const kept = "fn deliver(value: anyerror!u32) void {\n    _ = value;\n}\n\n" ++
        "pub fn switched(result: anyerror!u32) void {\n" ++
        "    _ = result catch |err| switch (err) {\n        error.WouldBlock => return,\n" ++
        "        else => {},\n    };\n    deliver(result);\n}\n\n" ++
        "pub fn branched(result: anyerror!u32) anyerror!u32 {\n" ++
        "    if (result) |value| {\n        _ = value;\n    } else |_| {}\n" ++
        "    return result;\n}\n\n" ++
        "pub fn polled(r: anytype) anyerror!void {\n" ++
        "    if (r.poll) |_| {} else |_| {}\n" ++
        "    return if (r.poll) |_| {} else |err| err;\n}\n";

    const dropped = "fn load() !u32 {\n    return 1;\n}\n\n" ++
        "pub fn dropped_call(other: anyerror!u32) anyerror!u32 {\n" ++
        "    if (load()) |value| {\n        _ = value;\n    } else |_| {}\n" ++
        "    return other;\n}\n\n" ++
        "pub fn unread(result: anyerror!u32) void {\n" ++
        "    if (result) |value| {\n        _ = value;\n    } else |_| {}\n}\n";

    try testing.expect_quiet(@This(), .zig, kept);
    try expect_count(.zig, dropped, 2);
}

test "a zig else prong that drops the caught error is reported" {
    const source = "fn store() !void {}\n\npub fn wildcard() void {\n" ++
        "    store() catch |err| switch (err) {\n        else => {},\n    };\n}\n\n" ++
        "pub fn wildcard_else() void {\n    if (store()) |_| {} else |err| switch (err) {\n" ++
        "        else => {},\n    }\n}\n\npub fn block() void {\n" ++
        "    store() catch |err| {\n        switch (err) {\n            else => {},\n" ++
        "        }\n    };\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 5, 9 }, .{ 11, 9 }, .{ 18, 13 } });
}

test "a zig error switch that names its errors or handles the rest is quiet" {
    const source = "fn store() !void {}\n\npub fn handled() !void {\n" ++
        "    store() catch |err| switch (err) {\n        error.OutOfMemory => {},\n" ++
        "        else => |other| return other,\n    };\n}\n\n" ++
        "pub fn unrelated(value: u32) void {\n    switch (value) {\n        else => {},\n" ++
        "    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a discarded call with arguments names its callee" {
    const source = "struct Error;\n\nfn print_stats(mode: u8) -> Result<(), Error> {\n    " ++
        "assert!(mode < 8);\n\n    Ok(())\n}\n\nfn run(mode: u8) {\n    let _ = " ++
        "print_stats(mode);\n}\n";

    try expect_count(.rust, source, 1);
}

test "a zig labeled block literal fallback is reported while real block work is quiet" {
    const reported = "fn load() !u32 {\n    return 1;\n}\n\n" ++
        "pub fn fallbacks() ?u32 {\n" ++
        "    const a = load() catch blk: {\n        break :blk 0;\n    };\n" ++
        "    const b = load() catch |err| blk: {\n        _ = err;\n        break :blk 0;\n" ++
        "    };\n" ++
        "    const c: ?u32 = load() catch blk: {\n        break :blk null;\n    };\n" ++
        "    const d = if (load()) |v| v else |err| blk: {\n        _ = err;\n" ++
        "        break :blk 0;\n    };\n" ++
        "    _ = .{ a, b, c, d };\n" ++
        "    return load() catch blk: {\n        break :blk 0;\n    };\n}\n";

    const quiet = "fn load() !u32 {\n    return 1;\n}\n\n" ++
        "fn compute() u32 {\n    return 2;\n}\n\n" ++
        "fn log() void {}\n\n" ++
        "pub fn handled(other: u32) u32 {\n" ++
        "    const a = load() catch blk: {\n        break :blk compute();\n    };\n" ++
        "    const b = load() catch blk: {\n        log();\n        break :blk 0;\n    };\n" ++
        "    const c = load() catch |err| blk: {\n        _ = err;\n        log();\n" ++
        "        break :blk 0;\n    };\n" ++
        "    const d = load() catch |err| blk: {\n        _ = other;\n        _ = err;\n" ++
        "        break :blk 0;\n    };\n" ++
        "    return a + b + c + d;\n}\n";

    try expect_count(.zig, reported, 5);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a javascript class or object method named catch is not a catch clause" {
    const source = "class Filter {\n" ++
        "    catch(exception: unknown, host: unknown) {}\n" ++
        "    public catch(exc: unknown, res: unknown) {}\n" ++
        "}\n" ++
        "const obj = { catch() {} };\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a javascript swallowing catch callback or one-line try honors an explanation comment" {
    const quiet = "// The error is ignored.\n" ++
        "promise.catch(() => {});\n" ++
        "// If this happens after close, ignore the error.\n" ++
        "await channel.ensureOpened().catch(() => {});\n" ++
        "// The error is ignored.\n" ++
        "promise.then(ok, () => {});\n" ++
        "// The error is ignored.\n" ++
        "promise\n    .then(ok)\n    .catch(() => {});\n" ++
        "// The error is ignored.\n" ++
        "try { work(); } catch (error) {}\n" ++
        "/*\n * Ignoring the error here.\n */\n" ++
        "function run() {\n    // The error is ignored.\n    try { work(); } catch (error) {}\n" ++
        "}\n";

    const reported = "try {\n    work();\n// The error is ignored.\n} catch (error) {}\n";

    const mid_chain = "function f(p) {\n" ++
        "    p\n" ++
        "        // ignore errors\n" ++
        "        .catch(() => {});\n" ++
        "    p.then(ok)\n" ++
        "        // The error is ignored.\n" ++
        "        .catch(() => {});\n" ++
        "    p\n" ++
        "        // The error is ignored.\n" ++
        "        .then(ok, () => {});\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
    try expect_count(.javascript, reported, 1);
    try expect_count(.javascript, mid_chain, 3);
}

test "javascript promise callbacks with commas, named functions, or function args report" {
    const source = "promise.catch(\n    () => {},\n);\n" ++
        "promise.then(\n    ok,\n    () => {},\n);\n" ++
        "promise.catch(() => {}, extra);\n" ++
        "promise.catch(function onError(error) {});\n" ++
        "promise.then(ok, function onError() {});\n" ++
        "promise.then(function (value) { use(value); }, function () {});\n" ++
        "promise.then(function (value) { use(value); }, () => {});\n";

    try expect_count(.javascript, source, 7);
}

test "javascript catch assigning to underscore does not swallow the error" {
    const source = "try { work(); } catch (error) { _ = error; }\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "javascript catch and promise handlers that only jump or return a literal report" {
    const reported = "function f(items, p) {\n" ++
        "    try { work(); } catch { return; }\n" ++
        "    try { work(); } catch { return null; }\n" ++
        "    try { work(); } catch (error) { return false; }\n" ++
        "    for (const item of items) {\n" ++
        "        try { work(item); } catch (error) { continue; }\n" ++
        "        try { work(item); } catch { break; }\n" ++
        "    }\n" ++
        "    p.catch(() => null);\n" ++
        "    p.catch(() => false);\n" ++
        "    p.catch(() => { return null; });\n" ++
        "    p.then(ok, () => undefined);\n" ++
        "}\n";

    const quiet = "function f(p, fallback) {\n" ++
        "    try { work(); } catch (error) { console.error(error); return null; }\n" ++
        "    try { work(); } catch (error) { return error; }\n" ++
        "    try { work(); } catch { return fallback; }\n" ++
        "    p.catch((error) => error);\n" ++
        "    p.catch(() => fallback);\n" ++
        "    // The error is ignored.\n" ++
        "    p.catch(() => null);\n" ++
        "    // The error is ignored.\n" ++
        "    try { work(); } catch { return null; }\n" ++
        "}\n";

    try expect_count(.javascript, reported, 9);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "typescript dropped fallible calls report after headers, labels, ASI, await, and void" {
    const source = "function load(): Error | null {\n    return null;\n}\n" ++
        "async function asyncLoad(): Promise<Error | undefined> {\n    return undefined;\n}\n" ++
        "async function run(ready: boolean, kind: number) {\n" ++
        "    if (ready) load()\n" ++
        "    else load()\n" ++
        "    for (;;) load();\n" ++
        "    while (ready) load()\n" ++
        "    do load(); while (ready)\n" ++
        "    outer: load()\n" ++
        "    switch (kind) {\n        case 1: load()\n        default: load()\n    }\n" ++
        "    const value = 1\n" ++
        "    load()\n" ++
        "    await asyncLoad();\n" ++
        "    void asyncLoad();\n" ++
        "    void await asyncLoad();\n" ++
        "}\n";

    try expect_count(.typescript, source, 12);
}

test "typescript assertion and type-predicate functions are not fallible" {
    const source = "function check(value: unknown): asserts value is Error {\n" ++
        "    if (!(value instanceof Error)) throw new Error();\n}\n" ++
        "function isErrorLike(error: unknown): error is Error {\n" ++
        "    return error instanceof Error;\n}\n" ++
        "class Schema {\n" ++
        "    static assert(value: unknown): asserts value is Error {\n" ++
        "        if (!(value instanceof Error)) throw new Error();\n    }\n}\n" ++
        "function run(input: unknown) {\n" ++
        "    check(input);\n" ++
        "    isErrorLike(input);\n" ++
        "    Schema.assert(input);\n}\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "typescript fallible call resolution honors shadowing, object literals, and namespaces" {
    const source = "function top(): Error {\n    return new Error(\"x\");\n}\n" ++
        "function shadowedParam(top: () => number) {\n    top();\n}\n" ++
        "function shadowedConst() {\n    const top = () => 1;\n    top();\n}\n" ++
        "function shadowedBlock() {\n    {\n        let top = () => 1;\n" ++
        "        top();\n    }\n}\n" ++
        "const object = {\n    load(): Error {\n        return new Error(\"x\");\n    },\n};\n" ++
        "namespace Space {\n    export function inner(): Error {\n" ++
        "        return new Error(\"x\");\n    }\n}\n" ++
        "function unshadowed() {\n    object.load();\n    Space.inner();\n    top();\n}\n";

    try testing.expect_anchors(
        @This(),
        .typescript,
        source,
        &.{ .{ 28, 5 }, .{ 29, 5 }, .{ 30, 5 } },
    );
}

test "typed discard declarations report in rust, go, and odin" {
    const rust_reported =
        \\fn load() -> Result<u32, String> { Ok(1) }
        \\fn run() {
        \\    let _: Result<u32, String> = load();
        \\    let _x: Result<u32, String> = load();
        \\    let mut _y: Result<u32, String> = load();
        \\}
        \\
    ;

    const rust_quiet =
        \\fn load() -> Result<u32, String> { Ok(1) }
        \\fn run() {
        \\    let x: Result<u32, String> = load();
        \\    assert!(x.is_ok());
        \\}
        \\
    ;

    const go_reported =
        \\package p
        \\
        \\func save() error { return nil }
        \\func pair() (int, error) { return 1, nil }
        \\
        \\func run() {
        \\    var _ error = save()
        \\    var _ = save()
        \\    var x, _ = pair()
        \\    _ = x
        \\}
        \\
    ;

    const go_quiet =
        \\package p
        \\
        \\func save() error { return nil }
        \\func pair() (int, error) { return 1, nil }
        \\
        \\func run() error {
        \\    var err error = save()
        \\    if err != nil {
        \\        return err
        \\    }
        \\    var _, second = pair()
        \\    return second
        \\}
        \\
    ;

    const odin_reported =
        \\package p
        \\
        \\load :: proc() -> Error { return nil }
        \\
        \\run :: proc() {
        \\    _: Error = load()
        \\}
        \\
    ;

    try expect_count(.rust, rust_reported, 3);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try expect_count(.go, go_reported, 3);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try expect_count(.odin, odin_reported, 1);
}

test "go discard of Close, Commit, Flush, Rollback, and Sync reports unless local type is void" {
    const reported =
        \\package p
        \\
        \\import "os"
        \\
        \\func run(file *os.File, tx Tx, writer Writer) {
        \\    _ = file.Close()
        \\    _ = tx.Commit()
        \\    _ = writer.Flush()
        \\    _ = tx.Rollback()
        \\    _ = file.Sync()
        \\}
        \\
    ;

    const quiet =
        \\package p
        \\
        \\import "xhttp"
        \\
        \\type trackingWriter struct{}
        \\func (t *trackingWriter) Flush() {}
        \\
        \\type flusher interface {
        \\    Flush()
        \\}
        \\
        \\func run(f flusher, w any) {
        \\    var t trackingWriter
        \\    _ = t.Flush()
        \\    _ = f.Flush()
        \\    _ = xhttp.Flush(w)
        \\}
        \\
    ;

    try expect_count(.go, reported, 5);
    try testing.expect_quiet(@This(), .go, quiet);
}

test "standard library fallible calls report across go, rust, and odin" {
    const go_reported =
        \\package p
        \\
        \\import (
        \\    "os"
        \\    "strconv"
        \\)
        \\
        \\func run(path string, s string) {
        \\    os.Remove(path)
        \\    _ = os.Remove(path)
        \\    n, _ := strconv.Atoi(s)
        \\    failure := os.Remove(path)
        \\    if failure != nil {
        \\    }
        \\    _ = n
        \\}
        \\
    ;

    const go_quiet =
        \\package p
        \\
        \\import (
        \\    "os"
        \\    "strconv"
        \\)
        \\
        \\func run(path string, s string) error {
        \\    _, err := os.Open(path)
        \\    if err != nil {
        \\        return err
        \\    }
        \\    n, parseErr := strconv.Atoi(s)
        \\    if parseErr != nil {
        \\        return parseErr
        \\    }
        \\    _ = n
        \\    return nil
        \\}
        \\
    ;

    const rust_reported =
        \\use std::fs::remove_file;
        \\fn run(path: &str, out: &mut std::fs::File) {
        \\    let _ = std::fs::remove_file(path);
        \\    std::fs::remove_file(path);
        \\    let _ = remove_file(path);
        \\    let _ = out.flush();
        \\    let _ = out.write_all(b"x");
        \\    drop(std::fs::remove_file(path));
        \\}
        \\
    ;

    const rust_grouped =
        \\use std::{fs::{self, remove_file}, io};
        \\fn run(path: &str) {
        \\    let _ = remove_file(path);
        \\    let _ = fs::remove_file(path);
        \\}
        \\
    ;

    const rust_quiet =
        \\struct Local;
        \\impl Local {
        \\    fn flush(&mut self) {}
        \\}
        \\fn run(s: &mut Local, hasher: &mut Hasher, bytes: &[u8]) {
        \\    let _ = s.flush();
        \\    hasher.write(bytes);
        \\}
        \\
    ;

    const odin_reported =
        \\package p
        \\
        \\import "core:os"
        \\import "core:strconv"
        \\
        \\run :: proc(path: string, s: string) {
        \\    os.remove(path)
        \\    _ = os.remove(path)
        \\    n, _ := strconv.parse_int(s)
        \\    m := strconv.parse_int(s) or_else 0
        \\    _ = n + m
        \\}
        \\
    ;

    const odin_quiet =
        \\package p
        \\
        \\import "core:strconv"
        \\
        \\run :: proc(s: string) -> int {
        \\    n, ok := strconv.parse_int(s)
        \\    if !ok {
        \\        return 0
        \\    }
        \\    return n
        \\}
        \\
    ;

    try expect_count(.go, go_reported, 4);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try expect_count(.rust, rust_reported, 6);
    try expect_count(.rust, rust_grouped, 2);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try expect_count(.odin, odin_reported, 4);
    try testing.expect_quiet(@This(), .odin, odin_quiet);
}

test "javascript promise handlers report named noop, imported noop, and _.noop" {
    const reported =
        \\import { noop as importedNoop } from "./utils";
        \\import { NOOP } from "./utils";
        \\import _ from "lodash";
        \\function noop() {}
        \\const quiet = () => {};
        \\const alias = quiet;
        \\function run(p, ok) {
        \\    p.catch(noop);
        \\    p.then(ok, alias);
        \\    p.catch(Function.prototype);
        \\    p?.catch(importedNoop);
        \\    p.catch(NOOP);
        \\    p.catch(_.noop);
        \\    return p.catch(quiet);
        \\}
        \\
    ;

    const quiet =
        \\import { handleError } from "./utils";
        \\function noop(e) { report(e); }
        \\function run(p, paramNoop) {
        \\    p.catch(noop);
        \\    p.catch(paramNoop);
        \\    p.catch(handleError);
        \\    let handler = () => {};
        \\    handler = (e) => report(e);
        \\    p.catch(handler);
        \\    // The error is ignored.
        \\    p.catch(Function.prototype);
        \\}
        \\
    ;

    try expect_count(.javascript, reported, 7);
    try expect_count(.typescript, reported, 7);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript catch blocks and callbacks that only read or void the error report" {
    const reported =
        \\function run(p) {
        \\    try { g(); } catch (e) { void e; }
        \\    try { g(); } catch (e) { e; }
        \\    try { g(); } catch (e) { void 0; }
        \\    try { g(); } catch (e) { void e; return null; }
        \\    p.catch((e) => { void e; });
        \\    p.catch((e) => { e; });
        \\    p.catch((e) => void e);
        \\    p.catch(e => void e);
        \\}
        \\
    ;

    const quiet =
        \\function run(p) {
        \\    try { g(); } catch (e) { void log(e); }
        \\    try { g(); } catch (e) { _ = e; }
        \\    try { g(); } catch (e) { return e; }
        \\    p.catch((e) => e);
        \\    try { g(); } catch (e) { void e; report(e); }
        \\    // The error is ignored.
        \\    try { g(); } catch (e) { void e; }
        \\}
        \\
    ;

    try expect_count(.javascript, reported, 8);
    try expect_count(.typescript, reported, 8);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "typescript unread underscore const and let discards report for fallible calls" {
    const reported =
        \\function load(): Error | undefined { return undefined; }
        \\async function asyncLoad(): Promise<Error | undefined> { return undefined; }
        \\const object = {
        \\    load(): Error | undefined { return undefined; },
        \\};
        \\async function run() {
        \\    const _ = load();
        \\    let _a = load();
        \\    const _typed: Error | undefined = load();
        \\    const _b = await asyncLoad();
        \\    const _c = asyncLoad();
        \\    const _d = object.load();
        \\}
        \\
    ;

    const quiet =
        \\function load(): Error | undefined { return undefined; }
        \\function ok(): number { return 1; }
        \\export const _ = load();
        \\function run() {
        \\    const _err = load();
        \\    if (_err) throw _err;
        \\    const err = load();
        \\    const _unused = ok();
        \\    _ = err;
        \\    return err;
        \\}
        \\
    ;

    try expect_count(.typescript, reported, 6);
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "rust unawaited async fallible calls stay quiet under TS028" {
    const quiet =
        \\struct S;
        \\impl S {
        \\    async fn load(&self) -> Result<u32, String> { Ok(1) }
        \\}
        \\async fn load() -> Result<u32, String> { Ok(1) }
        \\fn make() -> impl Future<Output = Result<u32, String>> { async { Ok(1) } }
        \\fn run(s: S) {
        \\    load();
        \\    let _ = load();
        \\    let _x = load();
        \\    drop(load());
        \\    make();
        \\    let _ = make();
        \\    s.load();
        \\    let _ = s.load();
        \\    S::load(&s);
        \\    let _ = S::load(&s);
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .rust, quiet);
}

test "rust awaited async fallible calls report when discarded or dropped" {
    const reported =
        \\struct S;
        \\impl S {
        \\    async fn load(&self) -> Result<u32, String> { Ok(1) }
        \\}
        \\mod inner {
        \\    pub async fn load() -> Result<u32, String> { Ok(1) }
        \\}
        \\async fn load() -> Result<u32, String> { Ok(1) }
        \\async fn run(s: S) -> u32 {
        \\    let _ = load().await;
        \\    let _x = load().await;
        \\    let _: Result<u32, String> = load().await;
        \\    load().await;
        \\    drop(load().await);
        \\    let _ = load().await.ok();
        \\    let _ = s.load().await;
        \\    let _ = S::load(&s).await;
        \\    let _ = inner::load().await;
        \\    load().await.unwrap_or(0)
        \\}
        \\
    ;

    const quiet =
        \\async fn ok() -> u32 { 1 }
        \\async fn load() -> Result<u32, String> { Ok(1) }
        \\async fn run() {
        \\    let _ = ok().await;
        \\    ok().await;
        \\    let res = load().await;
        \\    assert!(res.is_ok());
        \\}
        \\
    ;

    try expect_count(.rust, reported, 10);
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "a fallible call that is a header's own statement is reported, and its condition is not" {
    const go = "package p\n\nfunc a() error { return nil }\n\nfunc d(b int) {\n" ++
        "\tswitch c := b; a() {\n\tcase nil:\n\t\t_ = c\n\t}\n" ++
        "\tif a(); b > 0 {\n\t} else if a(); b > 1 {\n\t}\n" ++
        "\tfor a(); b > 0; a() {\n\t}\n\tswitch a(); b {\n\t}\n" ++
        "\tif c := a(); c == nil {\n\t}\n\tswitch a() {\n\t}\n}\n";

    const odin = "package p\n\nError :: enum { None, Bad }\n\n" ++
        "a :: proc() -> Error { return .Bad }\n\nd :: proc(b: int) {\n" ++
        "    #partial switch c := b; a() {\n    }\n    if a(); b > 0 {\n    }\n" ++
        "    for ; b > 0; a() {\n    }\n    #partial switch a() {\n    }\n}\n";

    try testing.expect_anchors(@This(), .go, go, &.{
        .{ 10, 5 },
        .{ 11, 12 },
        .{ 13, 6 },
        .{ 13, 18 },
        .{ 15, 9 },
    });

    try testing.expect_anchors(@This(), .odin, odin, &.{ .{ 10, 8 }, .{ 12, 18 } });
}

test "go and odin error discarded beside an indexed target reports" {
    const go_source =
        \\package p
        \\
        \\import "errors"
        \\
        \\func makeValue(x int) (int, error) {
        \\    if x < 0 {
        \\        return 0, errors.New("negative")
        \\    }
        \\    return x, nil
        \\}
        \\
        \\func fill(out []int) {
        \\    for i := range out {
        \\        out[i], _ = makeValue(i)
        \\    }
        \\    first, _ := makeValue(1)
        \\    out[0] = first
        \\}
        \\
    ;

    const odin_source =
        \\package p
        \\
        \\Error :: enum {
        \\    None,
        \\    Bad,
        \\}
        \\
        \\make_value :: proc(x: int) -> (value: int, err: Error) {
        \\    return x, .None
        \\}
        \\
        \\fill :: proc(out: []int) {
        \\    for i in 0..<len(out) {
        \\        out[i], _ = make_value(i)
        \\    }
        \\    first, _ := make_value(1)
        \\    out[0] = first
        \\    value: int
        \\    value, _ = make_value(2)
        \\    out[0] = value
        \\}
        \\
    ;

    try expect_count(.go, go_source, 2);
    try expect_count(.odin, odin_source, 3);
}

test "a go result counts by its type and not by its name" {
    const quiet =
        \\package p
        \\
        \\type held struct{}
        \\
        \\func count() (raceErrors int64) { return 1 }
        \\
        \\func names() (errorA, errorB int) { return 1, 2 }
        \\
        \\func only() (ok bool) { return true }
        \\
        \\func (h held) total() (errno int) { return 1 }
        \\
        \\func taken[T any](value T, ok bool) {}
        \\
        \\func run(h held) {
        \\    count()
        \\    names()
        \\    only()
        \\    h.total()
        \\    taken(1, true)
        \\}
        \\
    ;

    const reported =
        \\package p
        \\
        \\type MyError struct{}
        \\
        \\func pair() (value int, ok bool) { return 1, true }
        \\
        \\func plain() (int, bool) { return 1, true }
        \\
        \\func two() (a, ok bool) { return true, true }
        \\
        \\func both() (n int, err error) { return 1, nil }
        \\
        \\func custom() (held *MyError, n int) { return nil, 1 }
        \\
        \\func given[T any](value T) (T, bool) { return value, true }
        \\
        \\func run() {
        \\    pair()
        \\    plain()
        \\    two()
        \\    both()
        \\    custom()
        \\    given(1)
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .go, quiet);
    try testing.expect_anchors(@This(), .go, reported, &.{
        .{ 18, 5 },
        .{ 19, 5 },
        .{ 20, 5 },
        .{ 21, 5 },
        .{ 22, 5 },
        .{ 23, 5 },
    });
}

test "an odin result counts by its type and not by its name" {
    const quiet =
        \\package p
        \\
        \\count :: proc() -> (race_errors: int) { return 1 }
        \\
        \\names :: proc() -> (error_a, error_b: int) { return 1, 2 }
        \\
        \\only :: proc() -> (ok: bool) { return true }
        \\
        \\valued :: proc() -> (n := 1, errors := 2) { return }
        \\
        \\run :: proc() {
        \\    count()
        \\    names()
        \\    only()
        \\    valued()
        \\}
        \\
    ;

    const reported =
        \\package p
        \\
        \\My_Error :: enum { None, Bad }
        \\
        \\pair :: proc() -> (value: int, ok: bool) { return 1, true }
        \\
        \\plain :: proc() -> (int, bool) { return 1, true }
        \\
        \\two :: proc() -> (a, ok: bool) { return true, true }
        \\
        \\both :: proc() -> (n: int, err: My_Error) { return 1, .None }
        \\
        \\valued :: proc() -> (n := 1, err := My_Error.None) { return }
        \\
        \\run :: proc() {
        \\    pair()
        \\    plain()
        \\    two()
        \\    both()
        \\    valued()
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .odin, quiet);
    try testing.expect_anchors(@This(), .odin, reported, &.{
        .{ 16, 5 },
        .{ 17, 5 },
        .{ 18, 5 },
        .{ 19, 5 },
        .{ 20, 5 },
    });
}

test "a comment above a braceless body explains the callback in it" {
    const quiet =
        \\while (ready)
        \\    // The error is ignored.
        \\    promise.catch(() => {});
        \\for (let i = 0; i < 1; i++)
        \\    // The error is ignored.
        \\    promise.catch(() => {});
        \\label:
        \\// The error is ignored.
        \\promise.catch(() => {});
        \\if (ready)
        \\    // The error is ignored.
        \\    promise.then(use, () => {});
        \\// The error is ignored.
        \\if (ready)
        \\    promise.catch(() => {});
        \\
    ;

    const reported =
        \\if (ready)
        \\    // Runs once.
        \\    promise.catch(() => {});
        \\// The error is ignored.
        \\if (ready) {
        \\    promise.catch(() => {});
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .javascript, reported, &.{ .{ 3, 13 }, .{ 6, 13 } });
}

test "a noop loaded with require is a noop" {
    const loads = [_][]const u8{
        "const _ = require(\"lodash\");\np.catch(_.noop);\n",
        "let _ = require(\"lodash\");\np.catch(_.noop);\n",
        "const noop = require(\"lodash/noop\");\np.catch(noop);\n",
        "const { noop } = require(\"./utils\");\np.catch(noop);\n",
        "const { noop: quiet } = require(\"./utils\");\np.catch(quiet);\n",
        "const { noop } = await import(\"./utils\");\np.catch(noop);\nexport {};\n",
    };

    const others = [_][]const u8{
        "const _ = build(\"lodash\");\np.catch(_.noop);\n",
        "let _ = require(\"lodash\");\n_ = other;\np.catch(_.noop);\n",
        "const { log } = require(\"./utils\");\np.catch(log);\n",
        "const { log: held } = require(\"./utils\");\np.catch(held);\n",
        "function run(require) {\n    const _ = require(\"x\");\n    p.catch(_.noop);\n}\n",
    };

    for (loads) |source| {
        try testing.expect_anchors(@This(), .javascript, source, &.{.{ 2, 3 }});
    }

    for (others) |source| {
        try testing.expect_quiet(@This(), .javascript, source);
    }
}

test "parentheses around a dropped call change nothing" {
    const typescript =
        \\async function load(): Promise<Error | undefined> { return undefined; }
        \\function sync(): Error | undefined { return undefined; }
        \\async function run() {
        \\    (sync());
        \\    await (load());
        \\    void (load());
        \\    (await load());
        \\    ((sync()));
        \\    use((sync()));
        \\    const held = (sync());
        \\    return (held);
        \\}
        \\
    ;

    const rust = "fn load() -> Result<u32, String> {\n    Ok(1)\n}\n\n" ++
        "fn run() {\n    (load());\n    ((load()));\n    use_it((load()));\n" ++
        "    let held = (load());\n" ++
        "    (load()).unwrap();\n    drop_it(held);\n}\n";

    const go = "package p\n\nfunc load() error {\n    return nil\n}\n\n" ++
        "func run() {\n    (load())\n    use((load()))\n    held := (load())\n    use(held)\n}\n";

    try testing.expect_anchors(@This(), .typescript, typescript, &.{
        .{ 4, 6 },
        .{ 5, 5 },
        .{ 6, 5 },
        .{ 7, 6 },
        .{ 8, 7 },
    });

    try testing.expect_anchors(@This(), .rust, rust, &.{ .{ 6, 6 }, .{ 7, 7 } });
    try testing.expect_anchors(@This(), .go, go, &.{.{ 8, 6 }});
}

test {
    _ = @import("no_silent_error_swallow_test.zig");
}
