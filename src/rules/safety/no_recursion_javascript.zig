const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion = @import("no_recursion.zig");
const no_recursion_field_calls = @import("no_recursion_field_calls.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const ExtraGraph = no_recursion.ExtraGraph;
const Calls = scylla.Calls;
const FieldCalls = no_recursion_field_calls.FieldCalls;
const Function = scylla.Calls.Function;
const JsKind = scylla.javascript.Kind;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const Span = scylla.Span;

const AliasStep = struct {
    declarator_offset: u32,
    rhs: JsView,
};

const FieldCall = struct {
    call: JsView,
    name: []const u8,
    owner: u32,

    fn of(context: *const Context, node: u32) ?FieldCall {
        assert(is_script(context.front.language));
        assert(node < context.front.node_count());

        const assign = context.view(node).javascript;
        if (assign.kind() != .assignment_expression) return null;

        var children = assign.children();
        const lhs = unwrap_down(children.next() orelse return null);
        const rhs = unwrap_down(children.next() orelse return null);
        if (rhs.kind() != .call_expression) return null;

        if (lhs.kind() != .member_expression) {
            if (lhs.kind() != .subscript_expression) return null;
        }

        const name = member_name_of(context, lhs) orelse return null;
        if (name.len == 0) return null;

        const member = lhs.as_member() orelse return null;
        const object = unwrap_down(member.object() orelse return null);
        if (object.kind() != .this) return null;

        const owner = enclosing_this_container(context, object) orelse return null;

        return .{ .call = rhs, .name = name, .owner = owner };
    }
};

const FieldQuery = struct {
    call_offset: u32,
    name: []const u8,
    resolved: []const []const u8,
    this_container: ?u32,
};

const TargetList = struct {
    count: u32 = 0,
    items: [targets_max]u32 = undefined,

    fn push(list: *TargetList, target: u32) void {
        assert(list.count <= targets_max);
        assert(target < std.math.maxInt(u32));

        for (list.items[0..list.count]) |held| {
            if (held == target) return;
        }

        if (list.count >= targets_max) return;

        list.items[list.count] = target;
        list.count += 1;
    }

    fn slice(list: *const TargetList) []const u32 {
        assert(list.count <= targets_max);

        return list.items[0..list.count];
    }
};

const alias_hop_max: u32 = 4;
const expression_step_max: u32 = 16;
const frame_depth_max = scylla.limits.parse_depth_max;
const targets_max: u32 = 32;

const synchronous_callback_leading_methods = [_][]const u8{
    "every",
    "filter",
    "find",
    "findIndex",
    "findLast",
    "findLastIndex",
    "flatMap",
    "forEach",
    "map",
    "reduce",
    "reduceRight",
    "some",
    "sort",
    "toSorted",
};

const synchronous_callback_second_methods = [_][]const u8{ "replace", "replaceAll" };

pub fn edges_collect(context: *const Context, extra: *ExtraGraph) void {
    assert(is_script(context.front.language));
    assert(extra.edge_count == 0);

    if (context.tables.functions().len == 0) return;

    var rows: [no_recursion_field_calls.row_count_max]FieldCalls.Row = undefined;

    edges_collect_within(context, extra, &rows);
}

fn edges_collect_within(context: *const Context, extra: *ExtraGraph, rows: []FieldCalls.Row) void {
    assert(is_script(context.front.language));
    assert(extra.edge_count == 0);

    var fields: FieldCalls = .{ .rows = rows };

    field_calls_collect(context, &fields);

    for (context.front.nodes_of(.call)) |node_index| {
        const call_view = context.view(node_index).javascript;
        if (call_view.kind() != .call_expression) continue;

        const source = enclosing_function_of(context, call_view) orelse continue;

        visit_call(context, extra, &fields, call_view, source);
    }
}

fn field_calls_collect(context: *const Context, fields: *FieldCalls) void {
    assert(is_script(context.front.language));
    assert(fields.count == 0);

    for (context.front.nodes_of(.assignment)) |node| {
        const field_call = FieldCall.of(context, node) orelse continue;
        const container: FieldCalls.Owner = .{ .container = field_call.owner };

        fields.push(&.{ .name = field_call.name, .owner = .any }, node);
        fields.push(&.{ .name = field_call.name, .owner = container }, node);

        const owner = context.view(field_call.owner).javascript;
        if (!is_class_kind(owner.kind())) continue;

        const type_name = class_name_of(context, owner) orelse continue;

        fields.push(&.{ .name = field_call.name, .owner = .{ .type_name = type_name } }, node);
    }

    fields.finish();
}

pub fn is_script(language: Language) bool {
    const script = language == .javascript or language == .typescript;

    if (language == .javascript) assert(script);
    if (language == .python) assert(!script);

    return script;
}

pub fn declaration_offset_of(context: *const Context, function: *const Function) u32 {
    assert(is_script(context.front.language));
    assert(function.node < context.front.node_count());

    const node = context.view(function.node).javascript;
    const base = node.span().offset;

    const bound_expression = switch (node.kind()) {
        .arrow_function, .function_expression, .generator_function => true,
        else => false,
    };

    if (!bound_expression) return base;

    const offset = bound_offset_of(node) orelse base;

    assert(offset <= base);
    assert(offset < context.source.len);

    return offset;
}

fn bound_offset_of(node: JsView) ?u32 {
    assert(node.index() < node.node_count());

    const wrapped = unwrap_up(node);
    const parent = wrapped.parent() orelse return null;

    assert(parent.index() < wrapped.index());

    return switch (parent.kind()) {
        .variable_declarator => binding_target_offset(&.{ .parent = parent, .wrapped = wrapped }),
        .assignment_expression => assignment_target_offset(&.{
            .parent = parent,
            .wrapped = wrapped,
        }),
        .pair => binding_target_offset(&.{ .parent = parent, .wrapped = wrapped }),
        .field_definition, .public_field_definition => field_offset(parent),
        else => null,
    };
}

fn unwrap_up(node: JsView) JsView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..frame_depth_max) |_| {
        const parent = current.parent() orelse break;

        switch (parent.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => current = parent,
            else => break,
        }
    }

    assert(current.index() <= node.index());

    return current;
}

fn binding_target_offset(options: *const struct { parent: JsView, wrapped: JsView }) ?u32 {
    assert(options.parent.index() < options.wrapped.index());
    assert(options.parent.kind() == .variable_declarator or options.parent.kind() == .pair);

    const first = options.parent.child_first() orelse return null;
    if (first.index() == options.wrapped.index()) return null;
    return first.span().offset;
}

fn assignment_target_offset(options: *const struct { parent: JsView, wrapped: JsView }) ?u32 {
    assert(options.parent.kind() == .assignment_expression);
    assert(options.parent.index() < options.wrapped.index());

    var children = options.parent.children();
    const lhs = children.next() orelse return null;
    const rhs = children.next() orelse return null;
    if (rhs.index() != options.wrapped.index()) return null;
    return lhs.span().offset;
}

fn field_offset(field: JsView) ?u32 {
    assert(field.kind() == .field_definition or field.kind() == .public_field_definition);
    assert(field.index() < field.node_count());

    var children = field.children();

    for (0..field.node_count()) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .decorator) continue;
        return child.span().offset;
    }

    return field.span().offset;
}

fn visit_call(
    context: *const Context,
    extra: *ExtraGraph,
    fields: *const FieldCalls,
    call_view: JsView,
    source: u32,
) void {
    assert(call_view.kind() == .call_expression);
    assert(source < context.tables.functions().len);

    const call = call_view.as_call() orelse return;
    const raw_callee = call.callee() orelse return;
    const callee = unwrap_down(raw_callee);
    var targets: TargetList = .{};

    if (needs_extra_callee(context, &.{ .callee = callee, .raw_callee = raw_callee })) {
        resolve_callee(
            context,
            &.{ .call_view = call_view, .callee = callee, .raw_callee = raw_callee },
            &targets,
        );
    }

    const is_member = callee.kind() == .member_expression or callee.kind() == .subscript_expression;

    if (is_member) {
        if (synchronous_callback_argument_index(context, callee)) |argument_index| {
            if (call_argument_at(call_view, argument_index)) |callback| {
                resolve_callable(
                    context,
                    &.{ .call_view = call_view, .expression = callback },
                    &targets,
                );
            }
        }

        resolve_returned_field_targets(
            context,
            fields,
            &.{ .call_view = call_view, .member_view = callee },
            &targets,
        );
    }

    const span = call_view.span();

    for (targets.slice()) |target| {
        extra.push(context, .{ .call = span, .source = source, .target = target });
    }
}

fn needs_extra_callee(
    context: *const Context,
    options: *const struct { callee: JsView, raw_callee: JsView },
) bool {
    assert(options.raw_callee.index() < options.raw_callee.node_count());
    assert(options.callee.index() < options.callee.node_count());

    if (options.raw_callee.index() != options.callee.index()) return true;
    if (is_bind_call(context, options.callee)) return true;

    if (options.callee.kind() == .identifier_node) return is_const_alias(context, options.callee);

    const is_member = options.callee.kind() == .member_expression or
        options.callee.kind() == .subscript_expression;

    if (is_member) {
        if (is_arguments_callee(context, options.callee)) return true;

        const name = member_name_of(context, options.callee) orelse return false;
        return std.mem.eql(u8, name, "call") or std.mem.eql(u8, name, "apply");
    }

    return false;
}

fn resolve_callee(
    context: *const Context,
    options: *const struct { call_view: JsView, callee: JsView, raw_callee: JsView },
    targets: *TargetList,
) void {
    assert(options.call_view.kind() == .call_expression);
    assert(targets.count <= targets_max);
    assert(options.raw_callee.span().end() <= options.call_view.span().end());
    assert(options.raw_callee.span().contains(options.callee.span().offset));

    const is_member = options.callee.kind() == .member_expression or
        options.callee.kind() == .subscript_expression;

    if (is_member) {
        const name = member_name_of(context, options.callee);

        if (name) |word| {
            const rebinds = std.mem.eql(u8, word, "call") or std.mem.eql(u8, word, "apply");

            if (rebinds) {
                const object = if (options.callee.as_member()) |member| member.object() else null;

                if (object) |receiver| {
                    resolve_callable(
                        context,
                        &.{ .call_view = options.call_view, .expression = receiver },
                        targets,
                    );

                    return;
                }
            }
        }
    }

    resolve_callable(
        context,
        &.{ .call_view = options.call_view, .expression = options.raw_callee },
        targets,
    );
}

fn resolve_callable(
    context: *const Context,
    options: *const struct { call_view: JsView, expression: JsView },
    targets: *TargetList,
) void {
    assert(options.expression.index() < options.expression.node_count());
    assert(targets.count <= targets_max);

    var current = options.expression;
    var capture_limit: ?u32 = null;

    for (0..alias_hop_max + 1) |_| {
        current = unwrap_callable(context, current);

        if (current.kind() == .identifier_node) {
            if (in_with_body(current)) return;

            const binding_index = bound_index_of(context, current) orelse return;
            collect_binding_functions(context, binding_index, capture_limit, targets);

            const next = const_alias_rhs(context, binding_index) orelse return;
            const offset = next.declarator_offset;

            capture_limit = if (capture_limit) |previous| @min(previous, offset) else offset;
            current = next.rhs;
            continue;
        }

        const is_member = current.kind() == .member_expression or
            current.kind() == .subscript_expression;

        if (is_member) {
            if (is_arguments_callee(context, current)) {
                if (arguments_callee_target(context, current)) |target| targets.push(target);
                return;
            }

            member_targets_resolve(
                context,
                &.{ .call_view = options.call_view, .member_view = current },
                capture_limit,
                targets,
            );

            return;
        }

        return;
    }
}

fn const_alias_rhs(context: *const Context, binding_index: u32) ?AliasStep {
    const bindings = context.front.bindings();

    assert(is_script(context.front.language));
    assert(binding_index < bindings.count());

    const binding = bindings.at(binding_index);
    const declared = context.front.view(binding.node) orelse return null;
    const declaring = declared.declaring_of().javascript;
    if (declaring.kind() != .variable_declarator) return null;

    const parent = declaring.parent() orelse return null;
    if (parent.kind() != .lexical_declaration) return null;
    if (!parent.holds(.const_keyword)) return null;

    const declarator = declaring.as_declarator() orelse return null;
    const target = declarator.target() orelse return null;
    if (target.kind() != .identifier_node) return null;

    const rhs = declarator.value() orelse return null;
    const unwrapped = unwrap_down(rhs);
    if (no_recursion.function_row_of_node(context, unwrapped.index()) != null) return null;

    return .{ .declarator_offset = declaring.span().offset, .rhs = rhs };
}

fn is_const_alias(context: *const Context, identifier: JsView) bool {
    assert(identifier.kind() == .identifier_node);
    assert(identifier.index() < identifier.node_count());

    const binding_index = bound_index_of(context, identifier) orelse return false;
    return const_alias_rhs(context, binding_index) != null;
}

fn declared_value(declaring: JsView) ?JsView {
    assert(declaring.index() < declaring.node_count());

    if (declaring.kind() != .variable_declarator) return null;

    const declarator = declaring.as_declarator() orelse return null;

    return declarator.value();
}

fn collect_binding_functions(
    context: *const Context,
    binding_index: u32,
    capture_limit: ?u32,
    targets: *TargetList,
) void {
    const bindings = context.front.bindings();
    const functions = context.tables.functions();

    assert(binding_index < bindings.count());
    assert(targets.count <= targets_max);

    const bound = context.tables.rows_bound(binding_index);

    for (bound.first..bound.end) |position| {
        const row: u32 = @intCast(position);
        if (functions[row].overload) continue;

        if (binding_row_visible(
            context,
            .{ .binding_index = binding_index, .row = row },
            capture_limit,
        )) targets.push(row);
    }

    const binding = bindings.at(binding_index);

    if (context.front.view(binding.node)) |declared| {
        if (declared_value(declared.declaring_of().javascript)) |value| {
            const unwrapped = unwrap_down(value);

            if (no_recursion.function_row_of_node(context, unwrapped.index())) |row| {
                if (binding_row_visible(
                    context,
                    .{ .binding_index = binding_index, .row = row },
                    capture_limit,
                )) {
                    targets.push(row);
                }
            }
        }
    }

    for (context.writes().of(binding_index)) |write| {
        const reference_view = context.view(write.node).javascript;
        const assign = unwrap_up(reference_view).parent() orelse continue;
        if (assign.kind() != .assignment_expression) continue;

        var children = assign.children();
        const lhs = children.next() orelse continue;
        const rhs = children.next() orelse continue;
        if (lhs.index() != unwrap_up(reference_view).index()) continue;

        if (capture_limit) |limit| {
            if (assign.span().offset >= limit) continue;
        }

        const unwrapped = unwrap_down(rhs);
        const row = no_recursion.function_row_of_node(context, unwrapped.index()) orelse continue;
        targets.push(row);
    }
}

fn binding_row_visible(
    context: *const Context,
    options: struct { binding_index: u32, row: u32 },
    capture_limit: ?u32,
) bool {
    const functions = context.tables.functions();

    assert(options.row < functions.len);
    assert(options.binding_index < context.front.bindings().count());

    const limit = capture_limit orelse return true;
    const function = &functions[options.row];
    const offset = declaration_offset_of(context, function);
    if (offset < limit) return true;

    const kind = context.view(function.node).javascript.kind();
    const hoisted = kind == .function_declaration or kind == .generator_function_declaration;
    if (!hoisted) return false;

    return !binding_has_write(context, options.binding_index);
}

fn binding_has_write(context: *const Context, binding_index: u32) bool {
    assert(is_script(context.front.language));
    assert(binding_index < context.front.bindings().count());

    return context.writes().of(binding_index).len > 0;
}

fn member_targets_resolve(
    context: *const Context,
    options: *const struct { call_view: JsView, member_view: JsView },
    capture_limit: ?u32,
    targets: *TargetList,
) void {
    assert(options.member_view.kind() == .member_expression or
        options.member_view.kind() == .subscript_expression);
    assert(targets.count <= targets_max);

    const member = options.member_view.as_member() orelse return;
    const raw_receiver = member.object() orelse return;
    const receiver = unwrap_down(raw_receiver);
    const method_name = member_name_of(context, options.member_view) orelse return;

    if (receiver.kind() == .this) {
        const container = enclosing_this_container(context, receiver) orelse return;
        push_container_methods(context, container, method_name, capture_limit, targets);
        return;
    }

    var type_names: [Calls.method_targets_max][]const u8 = undefined;
    const resolved = context.tables.receiver_types_of(
        &.{
            .node = context.view(options.call_view.index()),
            .receiver = context.view(receiver.index()),
        },
        &type_names,
    );

    for (resolved) |type_name| {
        push_named_container_methods(
            context,
            &.{ .method_name = method_name, .type_name = type_name },
            capture_limit,
            targets,
        );
    }

    if (resolved.len == 0) {
        if (receiver.kind() == .identifier_node) {
            if (receiver_object_container(context, receiver)) |container| {
                push_container_methods(context, container, method_name, capture_limit, targets);
            }
        }
    }
}

fn push_container_methods(
    context: *const Context,
    container_node: u32,
    method_name: []const u8,
    capture_limit: ?u32,
    targets: *TargetList,
) void {
    const functions = context.tables.functions();

    assert(container_node < context.front.node_count());
    assert(method_name.len > 0);

    var methods = context.tables.methods_in(&.{ .container = container_node }, method_name);

    for (0..functions.len) |_| {
        const row = methods.next() orelse break;
        const function = &functions[row];
        if (is_accessor_node(context, function.node)) continue;
        if (!member_visible_before_capture(context, function, capture_limit)) continue;

        targets.push(row);
    }

    const container_view = context.view(container_node).javascript;
    if (!is_class_kind(container_view.kind())) return;

    const class_name = class_name_of(context, container_view) orelse return;

    for (context.tables.rows_named(method_name)) |row| {
        const function = &functions[row];
        if (function.overload) break;

        const owner = function.container_node orelse continue;
        if (owner == container_node) continue;
        if (!class_inherits_from(context, owner, class_name)) continue;
        if (is_accessor_node(context, function.node)) continue;
        if (!member_visible_before_capture(context, function, capture_limit)) continue;

        targets.push(row);
    }
}

fn push_named_container_methods(
    context: *const Context,
    options: *const struct { method_name: []const u8, type_name: []const u8 },
    capture_limit: ?u32,
    targets: *TargetList,
) void {
    const functions = context.tables.functions();

    assert(options.type_name.len > 0);
    assert(options.method_name.len > 0);

    var methods = context.tables.methods_in(&.{ .name = options.type_name }, options.method_name);

    for (0..functions.len) |_| {
        const row = methods.next() orelse break;
        const function = &functions[row];
        if (is_accessor_node(context, function.node)) continue;
        if (!member_visible_before_capture(context, function, capture_limit)) continue;

        targets.push(row);
    }
}

fn member_visible_before_capture(
    context: *const Context,
    function: *const Function,
    capture_limit: ?u32,
) bool {
    assert(is_script(context.front.language));
    assert(function.node < context.front.node_count());

    const limit = capture_limit orelse return true;
    const view = context.view(function.node).javascript;
    const parent = unwrap_up(view).parent() orelse return true;
    if (parent.kind() != .assignment_expression) return true;

    return declaration_offset_of(context, function) < limit;
}

fn resolve_returned_field_targets(
    context: *const Context,
    fields: *const FieldCalls,
    options: *const struct { call_view: JsView, member_view: JsView },
    targets: *TargetList,
) void {
    assert(options.member_view.kind() == .member_expression or
        options.member_view.kind() == .subscript_expression);
    assert(targets.count <= targets_max);

    if (fields.count == 0) return;

    const member = options.member_view.as_member() orelse return;
    const raw_receiver = member.object() orelse return;
    const receiver = unwrap_down(raw_receiver);
    const field_name = member_name_of(context, options.member_view) orelse return;
    if (field_name.len == 0) return;
    if (!fields.holds(field_name)) return;

    var type_names: [Calls.method_targets_max][]const u8 = undefined;

    const resolved = context.tables.receiver_types_of(
        &.{
            .node = context.view(options.call_view.index()),
            .receiver = context.view(receiver.index()),
        },
        &type_names,
    );

    const this_container = if (receiver.kind() == .this)
        enclosing_this_container(context, receiver)
    else
        null;

    const query: FieldQuery = .{
        .call_offset = options.call_view.span().offset,
        .name = field_name,
        .resolved = resolved,
        .this_container = this_container,
    };

    if (fields.state == .overflowed) {
        for (context.front.nodes_of(.assignment)) |node| {
            push_field_call(context, node, &query, targets);
        }

        return;
    }

    if (this_container) |container| {
        for (fields.of(&.{ .name = field_name, .owner = .{ .container = container } })) |row| {
            push_field_call(context, row.node, &query, targets);
        }
    }

    for (resolved) |type_name| {
        for (fields.of(&.{ .name = field_name, .owner = .{ .type_name = type_name } })) |row| {
            push_field_call(context, row.node, &query, targets);
        }
    }
}

fn push_field_call(
    context: *const Context,
    node: u32,
    query: *const FieldQuery,
    targets: *TargetList,
) void {
    assert(node < context.front.node_count());
    assert(query.name.len > 0);
    assert(targets.count <= targets_max);

    const field_call = FieldCall.of(context, node) orelse return;
    if (!std.mem.eql(u8, field_call.name, query.name)) return;

    const matches = container_matches_receiver(
        context,
        field_call.owner,
        query.this_container,
        query.resolved,
    );

    if (!matches) return;

    push_returned_functions_of_call(context, field_call.call, query.call_offset, targets);
}

fn container_matches_receiver(
    context: *const Context,
    owner: u32,
    this_container: ?u32,
    resolved: []const []const u8,
) bool {
    assert(owner < context.front.node_count());
    assert(resolved.len <= targets_max);

    if (this_container) |held| {
        if (held == owner) return true;
    }

    const view = context.view(owner).javascript;
    if (!is_class_kind(view.kind())) return false;

    const class_name = class_name_of(context, view) orelse return false;

    for (resolved) |type_name| {
        if (std.mem.eql(u8, type_name, class_name)) return true;
    }

    return false;
}

fn class_name_of(context: *const Context, view: JsView) ?[]const u8 {
    assert(is_class_kind(view.kind()));
    assert(view.index() < view.node_count());

    if (view.child_first_of(.identifier_node)) |ident| {
        const text = ident.text(context.source);
        if (text.len > 0) return text;
    }

    if (view.child_first_of(.type_identifier)) |ident| {
        const text = ident.text(context.source);
        if (text.len > 0) return text;
    }

    return null;
}

fn is_function_expression(kind: JsKind) bool {
    assert(kind.is_node());

    return kind == .arrow_function or kind == .function_expression;
}

fn push_returned_functions_of_call(
    context: *const Context,
    rhs_call: JsView,
    call_offset: u32,
    targets: *TargetList,
) void {
    assert(rhs_call.kind() == .call_expression);
    assert(call_offset < context.source.len);
    assert(targets.count <= targets_max);

    const call = rhs_call.as_call() orelse return;
    const callee = call.callee() orelse return;
    var helpers: TargetList = .{};

    resolve_callable(context, &.{ .call_view = rhs_call, .expression = callee }, &helpers);

    const functions = context.tables.functions();
    const returns = context.front.nodes_of(.@"return");

    for (helpers.slice()) |helper_row| {
        const helper_node = functions[helper_row].node;
        const helper_span = context.view(helper_node).span();
        const first = std.sort.partitionPoint(u32, returns, helper_node, node_precedes);

        for (returns[first..]) |returned_node| {
            const returned_view = context.view(returned_node).javascript;
            if (!helper_span.contains(returned_view.span().offset)) break;
            if (enclosing_function_of(context, returned_view) != helper_row) continue;

            const value = unwrap_down(returned_view.child_first() orelse continue);

            if (no_recursion.function_row_of_node(context, value.index())) |row| {
                targets.push(row);
                continue;
            }

            if (is_function_expression(value.kind())) {
                if (value.span().contains(call_offset)) {
                    targets.push(helper_row);
                    continue;
                }
            }

            resolve_callable(context, &.{ .call_view = rhs_call, .expression = value }, targets);
        }
    }
}

fn node_precedes(bound: u32, node: u32) bool {
    assert(bound < std.math.maxInt(u32));
    assert(node < std.math.maxInt(u32));

    return node < bound;
}

fn class_inherits_from(context: *const Context, class_node: u32, base_name: []const u8) bool {
    assert(class_node < context.front.node_count());
    assert(base_name.len > 0);

    const view = context.view(class_node).javascript;
    if (!is_class_kind(view.kind())) return false;

    const class = view.as_class() orelse return false;
    const heritage = class.heritage() orelse return false;
    const clause = heritage.child_first_of(.extends_clause) orelse return false;
    const first = clause.child_first() orelse return false;

    return std.mem.eql(u8, first.text(context.source), base_name);
}

fn is_accessor_node(context: *const Context, node: u32) bool {
    assert(node < context.front.node_count());
    assert(is_script(context.front.language));

    const view = context.view(node).javascript;
    if (view.kind() != .method_definition) return false;

    const start = view.token_start();
    const end = view.token_end();

    for (start..end) |index| {
        const position: u32 = @intCast(index);
        const token = view.token_at(position);
        const text = token.text(context.source);
        const is_accessor = std.mem.eql(u8, text, "get") or std.mem.eql(u8, text, "set");

        if (is_accessor) {
            if (position + 1 < end) {
                const kind_next = view.token_kind(position + 1);
                const names_a_method = kind_next != .paren_open and kind_next != .less;
                if (names_a_method) return true;
            }
        }

        if (view.token_kind(position) == .paren_open) break;
    }

    return false;
}

fn enclosing_this_container(context: *const Context, node: JsView) ?u32 {
    assert(node.kind() == .this);
    assert(node.index() < node.node_count());

    var current = node;

    for (0..frame_depth_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .abstract_class_declaration, .class, .class_declaration => return parent.index(),
            .object => return parent.index(),
            .function_declaration, .generator_function_declaration => return null,
            .function_expression, .generator_function => {
                if (no_recursion.function_row_of_node(context, parent.index())) |row| {
                    if (context.tables.functions()[row].container_node) |owner| return owner;
                }

                return null;
            },
            else => current = parent,
        }
    }

    return null;
}

fn receiver_object_container(context: *const Context, receiver: JsView) ?u32 {
    assert(receiver.kind() == .identifier_node);
    assert(receiver.index() < receiver.node_count());

    const binding_index = bound_index_of(context, receiver) orelse return null;
    const binding = context.front.bindings().at(binding_index);
    const declared = context.front.view(binding.node) orelse return null;
    const declaring = declared.declaring_of().javascript;

    if (is_class_kind(declaring.kind())) return declaring.index();
    if (declaring.kind() != .variable_declarator) return null;

    const declarator = declaring.as_declarator() orelse return null;
    const value = unwrap_down(declarator.value() orelse return null);

    if (value.kind() == .object) return value.index();
    if (is_class_kind(value.kind())) return value.index();

    return null;
}

fn synchronous_callback_argument_index(context: *const Context, callee: JsView) ?u32 {
    assert(callee.kind() == .member_expression or callee.kind() == .subscript_expression);
    assert(callee.index() < callee.node_count());

    const name = member_name_of(context, callee) orelse return null;
    if (word_in(name, &synchronous_callback_leading_methods)) return 0;
    if (word_in(name, &synchronous_callback_second_methods)) return 1;

    if (std.mem.eql(u8, name, "from")) {
        const member = callee.as_member() orelse return null;
        const receiver = unwrap_down(member.object() orelse return null);

        if (receiver.kind() == .identifier_node) {
            if (std.mem.eql(u8, receiver.text(context.source), "Array")) {
                if (bound_index_of(context, receiver) == null) return 1;
            }
        }
    }

    return null;
}

fn call_argument_at(call_view: JsView, target_index: u32) ?JsView {
    assert(call_view.kind() == .call_expression);
    assert(target_index <= 4);

    const call = call_view.as_call() orelse return null;
    var arguments = call.arguments();
    var index: u32 = 0;

    for (0..call_view.node_count()) |_| {
        const argument = arguments.next() orelse return null;
        if (index == target_index) return argument;
        index += 1;
    }

    return null;
}

fn is_arguments_callee(context: *const Context, member_view: JsView) bool {
    assert(member_view.kind() == .member_expression or
        member_view.kind() == .subscript_expression);
    assert(member_view.index() < member_view.node_count());

    const name = member_name_of(context, member_view) orelse return false;
    if (!std.mem.eql(u8, name, "callee")) return false;

    const member = member_view.as_member() orelse return false;
    const receiver = unwrap_down(member.object() orelse return false);
    if (receiver.kind() != .identifier_node) return false;
    if (!std.mem.eql(u8, receiver.text(context.source), "arguments")) return false;

    return bound_index_of(context, receiver) == null;
}

fn arguments_callee_target(context: *const Context, node: JsView) ?u32 {
    assert(node.index() < node.node_count());
    assert(is_script(context.front.language));

    var current = node;

    for (0..frame_depth_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .function_declaration,
            .function_expression,
            .generator_function,
            .generator_function_declaration,
            .method_definition,
            => return no_recursion.function_row_of_node(context, parent.index()),
            else => current = parent,
        }
    }

    return null;
}

fn enclosing_function_of(context: *const Context, node: JsView) ?u32 {
    assert(node.index() < node.node_count());
    assert(is_script(context.front.language));

    var child = node.under_boundary();

    for (0..frame_depth_max) |_| {
        const parent = child.parent() orelse return null;

        if (no_recursion.function_row_of_node(context, parent.index())) |row| {
            if (!is_non_body_function_child(child.kind())) return row;
        }

        child = parent.under_boundary();
    }

    return null;
}

fn unwrap_down(node: JsView) JsView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..expression_step_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse break,
            .sequence_expression,
            .type_assertion,
            => current = current.children().last() orelse break,
            else => break,
        }
    }

    assert(current.index() >= node.index());

    return current;
}

fn unwrap_callable(context: *const Context, node: JsView) JsView {
    assert(node.index() < node.node_count());
    assert(is_script(context.front.language));

    var current = node;

    for (0..expression_step_max) |_| {
        current = unwrap_down(current);

        if (!is_bind_call(context, current)) break;

        const call = current.as_call() orelse break;
        const callee = unwrap_down(call.callee() orelse break);
        const member = callee.as_member() orelse break;
        current = member.object() orelse break;
    }

    return current;
}

fn is_bind_call(context: *const Context, node: JsView) bool {
    assert(node.index() < node.node_count());
    assert(is_script(context.front.language));

    if (node.kind() != .call_expression) return false;

    const call = node.as_call() orelse return false;
    const callee = unwrap_down(call.callee() orelse return false);
    if (callee.kind() != .member_expression) {
        if (callee.kind() != .subscript_expression) return false;
    }

    const name = member_name_of(context, callee) orelse return false;
    return std.mem.eql(u8, name, "bind");
}

fn member_name_of(context: *const Context, member_view: JsView) ?[]const u8 {
    assert(member_view.kind() == .member_expression or
        member_view.kind() == .subscript_expression);
    assert(member_view.index() < member_view.node_count());

    const member = member_view.as_member() orelse return null;
    const property = member.property() orelse return null;

    switch (property.kind()) {
        .identifier_node, .private_property_identifier, .property_identifier => {
            return property.text(context.source);
        },
        .string_node => {
            const text = property.text(context.source);
            if (text.len < 2) return null;

            const quote = text[0];
            const quoted = quote == '"' or quote == '\'';
            if (!quoted) return null;
            if (text[text.len - 1] != quote) return null;

            return text[1 .. text.len - 1];
        },
        .template_string => {
            if (property.child_first_of(.template_substitution) != null) return null;

            const text = property.text(context.source);
            if (text.len < 2) return null;
            return text[1 .. text.len - 1];
        },
        else => return null,
    }
}

fn bound_index_of(context: *const Context, identifier: JsView) ?u32 {
    assert(identifier.kind() == .identifier_node);
    assert(identifier.index() < identifier.node_count());

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(identifier.span()) orelse return null;
    const reference = bindings.reference_at(reference_index);

    return switch (reference.resolution) {
        .bound => |held| held,
        else => null,
    };
}

fn in_with_body(node: JsView) bool {
    assert(node.index() < node.node_count());

    var child = node;

    for (0..frame_depth_max) |_| {
        const parent = child.parent() orelse return false;

        if (parent.kind() == .with_statement) {
            const first = parent.child_first() orelse return false;
            if (first.index() != child.index()) return true;
        }

        child = parent;
    }

    assert(child.index() <= node.index());

    return false;
}

fn is_class_kind(kind: JsKind) bool {
    const class = switch (kind) {
        .abstract_class_declaration, .class, .class_declaration => true,
        else => false,
    };

    if (kind == .class_declaration) assert(class);
    if (kind == .object) assert(!class);

    return class;
}

fn is_non_body_function_child(kind: JsKind) bool {
    const non_body = switch (kind) {
        .accessibility_modifier,
        .computed_property_name,
        .decorator,
        .identifier_node,
        .number_node,
        .override_modifier,
        .private_property_identifier,
        .property_identifier,
        .string_node,
        .type_annotation,
        .type_parameters,
        => true,
        else => false,
    };

    if (kind == .decorator) assert(non_body);
    if (kind == .statement_block) assert(!non_body);

    return non_body;
}

fn word_in(word: []const u8, list: []const []const u8) bool {
    assert(list.len > 0);
    assert(word.len <= std.math.maxInt(u32));

    for (list) |item| {
        if (std.mem.eql(u8, word, item)) return true;
    }

    return false;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(is_script(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(no_recursion, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "javascript overloaded methods, constructors, parameter and modifier fields report cycles" {
    const overloaded =
        \\class Parser {
        \\    parse(input: string): string;
        \\    parse(input: number): number;
        \\    parse(input: string | number): string | number {
        \\        return typeof input === "string" ? this.parse(1) : input;
        \\    }
        \\}
        \\
    ;

    const constructor_cycle =
        \\class Node {
        \\    child: Node | undefined;
        \\    constructor(depth: number) {
        \\        if (depth > 0) this.child = new Node(depth - 1);
        \\    }
        \\}
        \\class Req {
        \\    private constructor() {
        \\        Req.from();
        \\    }
        \\    static from(): Req {
        \\        return new Req();
        \\    }
        \\}
        \\
    ;

    const parameter_property =
        \\class Tree {
        \\    constructor(private readonly parent: Tree | undefined) {}
        \\    walk(): number {
        \\        return this.parent ? this.parent.walk() : 0;
        \\    }
        \\}
        \\
    ;

    const modifier_field =
        \\class Tree {
        \\    private parent: Tree | undefined;
        \\    walk(): number {
        \\        return this.parent ? this.parent.walk() : 0;
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .typescript, overloaded, &.{.{ 5, 44 }});
    try expect_count(.typescript, constructor_cycle, 3);
    try testing.expect_anchors(no_recursion, .typescript, parameter_property, &.{.{ 4, 30 }});
    try testing.expect_anchors(no_recursion, .typescript, modifier_field, &.{.{ 4, 30 }});
}

test "javascript typed receivers, named expressions, inheritance, branches and collections report" {
    const typed =
        \\class Cast {
        \\    walk(value: unknown): number {
        \\        return (value as Cast).walk(value);
        \\    }
        \\}
        \\class Loop {
        \\    children: Loop[] = [];
        \\    walk(): number {
        \\        for (const child of this.children) child.walk();
        \\        return 0;
        \\    }
        \\}
        \\class Index {
        \\    walk(items: Index[]): number {
        \\        return items[0].walk(items);
        \\    }
        \\}
        \\class Narrow {
        \\    walk(value: unknown): number {
        \\        return value instanceof Narrow ? value.walk(null) : 0;
        \\    }
        \\}
        \\class Getter {
        \\    get parent(): Getter | undefined {
        \\        return undefined;
        \\    }
        \\    walk(): number {
        \\        return this.parent ? this.parent.walk() : 0;
        \\    }
        \\}
        \\class Angle {
        \\    walk(value: unknown): number {
        \\        return (<Angle>value).walk(value);
        \\    }
        \\}
        \\let current: Assign | undefined;
        \\class Assign {
        \\    walk(): number {
        \\        const fresh = (current = new Assign());
        \\        return fresh.walk();
        \\    }
        \\}
        \\
    ;

    const named_and_class_expression =
        \\const walk = function step(n: number): number {
        \\    return n > 0 ? step(n - 1) : 0;
        \\};
        \\const Expr = class {
        \\    run(n: number): number {
        \\        return n > 0 ? this.run(n - 1) : 0;
        \\    }
        \\};
        \\
    ;

    const inherited =
        \\class Base {
        \\    step(n: number): number {
        \\        return n > 0 ? this.walk(n - 1) : 0;
        \\    }
        \\    walk(n: number): number {
        \\        return n;
        \\    }
        \\}
        \\class Sub extends Base {
        \\    walk(n: number): number {
        \\        return this.step(n);
        \\    }
        \\}
        \\
    ;

    const branch_assigned =
        \\let step: (n: number) => number;
        \\if (Math.random() > 0.5) {
        \\    step = (n) => walk(n);
        \\} else {
        \\    step = (n) => walk(n + 1);
        \\}
        \\function walk(n: number): number {
        \\    return step(n - 1);
        \\}
        \\
    ;

    const collections =
        \\class Tree {
        \\    children: Tree[] = [];
        \\    readonly frozen: readonly Tree[] = [];
        \\    maybe: Tree[] | undefined = undefined;
        \\    frames = new Set<Tree>();
        \\    lookup = new Map<string, Tree>();
        \\    get entries(): Iterable<Tree> {
        \\        return this.children;
        \\    }
        \\    dispose(): void {
        \\        this.children.forEach((child) => child.dispose());
        \\    }
        \\    toJSON(): object[] {
        \\        return this.children.map((child) => child.toJSON());
        \\    }
        \\    find(key: string): Tree | undefined {
        \\        return this.lookup.get(key)?.find(key);
        \\    }
        \\    walkSet(): void {
        \\        for (const frame of this.frames) frame.walkSet();
        \\    }
        \\    walkEntries(): void {
        \\        for (const entry of this.entries) entry.walkEntries();
        \\    }
        \\    walkFrozen(): void {
        \\        for (const item of this.frozen) item.walkFrozen();
        \\    }
        \\    walkMaybe(): void {
        \\        for (const item of this.maybe!) item.walkMaybe();
        \\    }
        \\}
        \\
    ;

    try expect_count(.typescript, typed, 7);
    try expect_count(.typescript, named_and_class_expression, 2);
    try expect_count(.typescript, inherited, 2);
    try expect_count(.typescript, branch_assigned, 3);
    try expect_count(.typescript, collections, 7);
}

test "javascript misread receivers, nested this, heritage class and self or cls stay quiet" {
    const nested_lambda =
        \\let update;
        \\class View {
        \\    constructor() {
        \\        update = () => this.update();
        \\    }
        \\}
        \\
    ;

    const nested_object_method =
        \\class Host {
        \\    push() {
        \\        const inner = {
        \\            push() {
        \\                return 1;
        \\            },
        \\        };
        \\        return inner.push();
        \\    }
        \\}
        \\
    ;

    const heritage_class =
        \\import type { Progress } from "./progress";
        \\export function run(progress: Progress): Progress {
        \\    return new class implements Progress {
        \\        report(value: string): void {
        \\            progress.report(value);
        \\        }
        \\    };
        \\}
        \\
    ;

    const self_cls =
        \\class Doc {
        \\    index(items) {
        \\        for (const cls of items) cls.index();
        \\    }
        \\    walk(self) {
        \\        return self.walk(null);
        \\    }
        \\}
        \\
    ;

    const nested_this =
        \\class Nested {
        \\    walk() {
        \\        return function () {
        \\            return this.walk();
        \\        };
        \\    }
        \\    climb() {
        \\        function inner() {
        \\            return this.climb();
        \\        }
        \\        return inner();
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .javascript, nested_lambda);
    try testing.expect_quiet(no_recursion, .javascript, nested_object_method);
    try testing.expect_quiet(no_recursion, .typescript, heritage_class);
    try testing.expect_quiet(no_recursion, .javascript, self_cls);
    try testing.expect_quiet(no_recursion, .javascript, nested_this);
}

test "javascript jsdoc types and with bodies stay quiet while union receivers bind edges" {
    const jsdoc =
        \\class Scope {
        \\    /** @type {Scope | null} */
        \\    parent = null;
        \\    declare(node) {
        \\        if (this.parent) this.parent.declare(node);
        \\    }
        \\}
        \\
    ;

    const with_body =
        \\function walk(n) {
        \\    with (FBL) {
        \\        if (n > 0) walk(n - 1);
        \\    }
        \\}
        \\
    ;

    const union_receiver =
        \\class Left {
        \\    cmp(other: Expr): number {
        \\        return other.cmp(this);
        \\    }
        \\}
        \\class Right {
        \\    cmp(other: Expr): number {
        \\        return 0;
        \\    }
        \\}
        \\type Expr = Left | Right;
        \\
    ;

    try testing.expect_quiet(no_recursion, .javascript, jsdoc);
    try testing.expect_quiet(no_recursion, .javascript, with_body);
    try testing.expect_anchors(no_recursion, .typescript, union_receiver, &.{.{ 3, 16 }});
}

test "javascript bound lambdas and expressions anchor on the binding line in indirect cycles" {
    const arrow =
        \\export const walk =
        \\    (n: number): number => (n > 0 ? other(n - 1) : 0);
        \\export const other = (n: number): number => walk(n);
        \\
    ;

    const member_bindings =
        \\const obj = {
        \\    walk:
        \\        (n: number): number => (n > 0 ? obj.other(n - 1) : 0),
        \\    other:
        \\        function (n: number): number {
        \\            return obj.walk(n);
        \\        },
        \\};
        \\class Box {
        \\    step =
        \\        (n: number): number => (n > 0 ? this.hop(n - 1) : 0);
        \\    hop =
        \\        (n: number): number => this.step(n);
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .typescript, arrow, &.{ .{ 1, 1 }, .{ 3, 1 } });
    try testing.expect_anchors(no_recursion, .typescript, member_bindings, &.{
        .{ 2, 5 },
        .{ 4, 5 },
        .{ 10, 5 },
        .{ 12, 5 },
    });
}

test "javascript functions held by properties, class fields, prototypes and members own calls" {
    const member_functions =
        \\const tree = {
        \\    walk: function (n) {
        \\        return n > 0 ? this.walk(n - 1) : 0;
        \\    },
        \\};
        \\function Observer() {}
        \\Observer.prototype.walk = function (n) {
        \\    return n > 0 ? this.walk(n - 1) : 0;
        \\};
        \\class FieldTree {
        \\    walk = (n) => (n > 0 ? this.walk(n - 1) : 0);
        \\}
        \\class Tabs {
        \\    render(button) {
        \\        button.onclick = () => {
        \\            this.render(button);
        \\        };
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .javascript, member_functions, &.{
        .{ 3, 24 },
        .{ 8, 20 },
        .{ 11, 28 },
    });
}

test "javascript getters, setters, nested same-name functions and super calls behave cleanly" {
    const accessors =
        \\class Node {
        \\    parent: Node | undefined;
        \\    get depth(): number {
        \\        return this.parent ? this.parent.depth + 1 : 0;
        \\    }
        \\    get total(): number {
        \\        return this.compute();
        \\    }
        \\    compute(): number {
        \\        return this.total + 1;
        \\    }
        \\    set value(v: number) {
        \\        this.value = v;
        \\    }
        \\}
        \\
    ;

    const nested_same_name =
        \\class Runner {
        \\    step(n: number): number {
        \\        function step(m: number): number {
        \\            return m > 0 ? step(m - 1) : 0;
        \\        }
        \\        return step(n);
        \\    }
        \\}
        \\
    ;

    const super_call =
        \\class Base {
        \\    walk(n: number): number {
        \\        return n;
        \\    }
        \\}
        \\class Sub extends Base {
        \\    walk(n: number): number {
        \\        return super.walk(n);
        \\    }
        \\}
        \\
    ;

    try expect_count(.typescript, accessors, 4);
    try testing.expect_anchors(no_recursion, .typescript, nested_same_name, &.{.{ 4, 28 }});
    try testing.expect_quiet(no_recursion, .typescript, super_call);
}

test "javascript accessors and subclass overrides dispatch through this report exact anchors" {
    const accessors =
        \\class Node {
        \\    parent: Node | undefined;
        \\
        \\    get depth(): number {
        \\        return this.parent ? this.parent.depth + 1 : 0;
        \\    }
        \\
        \\    get total(): number {
        \\        return this.compute();
        \\    }
        \\
        \\    compute(): number {
        \\        return this.total + 1;
        \\    }
        \\
        \\    set value(v: number) {
        \\        this.value = v;
        \\    }
        \\}
        \\
    ;

    const overrides =
        \\class Base {
        \\    run(): void {
        \\        this.step();
        \\    }
        \\
        \\    step(): void {
        \\        return;
        \\    }
        \\}
        \\
        \\class Sub extends Base {
        \\    step(): void {
        \\        this.run();
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .typescript, accessors, &.{
        .{ 5, 30 },
        .{ 8, 5 },
        .{ 12, 5 },
        .{ 17, 9 },
    });
    try testing.expect_anchors(no_recursion, .typescript, overrides, &.{ .{ 2, 5 }, .{ 12, 5 } });
}

test "javascript function values, aliases, comma calls, callbacks and arguments.callee report" {
    const function_values =
        \\function alias(n) {
        \\    const again = alias;
        \\    return again(n - 1);
        \\}
        \\
        \\function comma(n) {
        \\    return (0, comma)(n - 1);
        \\}
        \\
        \\function visit(nodes) {
        \\    nodes.forEach(visit);
        \\}
        \\
        \\class Tree {
        \\    render(child) {
        \\        return this.children.map(this.render, this);
        \\    }
        \\}
        \\
        \\function callee(n) {
        \\    return arguments.callee(n - 1);
        \\}
        \\
    ;

    const array_from_and_replace =
        \\function mapNode(node) {
        \\    return Array.from(node.children, mapNode);
        \\}
        \\
        \\function expand(text) {
        \\    return text.replace(/x/g, expand);
        \\}
        \\
    ;

    const wrapper_quiet =
        \\function fn(n) {
        \\    return n + 1;
        \\}
        \\const original = fn;
        \\fn = function (n) {
        \\    return original(n);
        \\};
        \\let dynamic = (n) => n;
        \\const prior = dynamic;
        \\dynamic = (n) => prior(n);
        \\
    ;

    try testing.expect_anchors(no_recursion, .javascript, function_values, &.{
        .{ 3, 12 },
        .{ 7, 12 },
        .{ 11, 5 },
        .{ 21, 12 },
        .{ 16, 16 },
    });
    try testing.expect_anchors(no_recursion, .javascript, array_from_and_replace, &.{
        .{ 2, 12 },
        .{ 6, 12 },
    });
    try testing.expect_quiet(no_recursion, .javascript, wrapper_quiet);
}

test "javascript async callbacks, returned field lambdas, and member wrappers" {
    const async_callbacks =
        \\function poll() {
        \\    setTimeout(() => poll(), 1000);
        \\}
        \\
        \\class Loader {
        \\    load() {
        \\        return fetch("/x").then(() => this.load());
        \\    }
        \\
        \\    render() {
        \\        this.button.addEventListener("click", () => this.render());
        \\    }
        \\}
        \\
    ;

    const member_wrapper =
        \\const current = {};
        \\const previous = current.update;
        \\current.update = function (value) {
        \\    return previous(value);
        \\};
        \\let dynamic = {};
        \\const prior = dynamic.step;
        \\dynamic.step = function (value) {
        \\    return prior.call(this, value);
        \\};
        \\
    ;

    const returned_field =
        \\class IgnoreFile {
        \\    private isPathIgnored: (path: string) => boolean;
        \\    constructor(private parent?: IgnoreFile) {
        \\        this.isPathIgnored = this.parse(this.parent);
        \\    }
        \\    private parse(parent?: IgnoreFile) {
        \\        const isPathIgnored = (path: string) => {
        \\            if (parent) {
        \\                return parent.isPathIgnored(path);
        \\            }
        \\            return false;
        \\        };
        \\        return isPathIgnored;
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .javascript, async_callbacks, &.{
        .{ 2, 22 },
        .{ 7, 39 },
        .{ 11, 53 },
    });
    try testing.expect_quiet(no_recursion, .javascript, member_wrapper);
    try testing.expect_anchors(no_recursion, .typescript, returned_field, &.{.{ 9, 24 }});
}

test "TIGER-1678 and TIGER-1714 wide typescript union receivers and constructor prototypes report" {
    const wide_union =
        \\class E0 { cmp(o: Expr): number { return o.cmp(this); } }
        \\class E1 { cmp(o: Expr): number { return 0; } }
        \\class E2 { cmp(o: Expr): number { return 0; } }
        \\class E3 { cmp(o: Expr): number { return 0; } }
        \\class E4 { cmp(o: Expr): number { return 0; } }
        \\class E5 { cmp(o: Expr): number { return 0; } }
        \\class E6 { cmp(o: Expr): number { return 0; } }
        \\class E7 { cmp(o: Expr): number { return 0; } }
        \\class E8 { cmp(o: Expr): number { return 0; } }
        \\class E9 { cmp(o: Expr): number { return 0; } }
        \\class E10 { cmp(o: Expr): number { return 0; } }
        \\class E11 { cmp(o: Expr): number { return 0; } }
        \\class E12 { cmp(o: Expr): number { return 0; } }
        \\class E13 { cmp(o: Expr): number { return 0; } }
        \\class E14 { cmp(o: Expr): number { return 0; } }
        \\class E15 { cmp(o: Expr): number { return 0; } }
        \\class E16 { cmp(o: Expr): number { return 0; } }
        \\class E17 { cmp(o: Expr): number { return 0; } }
        \\class E18 { cmp(o: Expr): number { return 0; } }
        \\class E19 { cmp(o: Expr): number { return 0; } }
        \\class E20 { cmp(o: Expr): number { return 0; } }
        \\class E21 { cmp(o: Expr): number { return 0; } }
        \\class E22 { cmp(o: Expr): number { return 0; } }
        \\class E23 { cmp(o: Expr): number { return 0; } }
        \\class E24 { cmp(o: Expr): number { return 0; } }
        \\class E25 { cmp(o: Expr): number { return 0; } }
        \\class E26 { cmp(o: Expr): number { return 0; } }
        \\class E27 { cmp(o: Expr): number { return 0; } }
        \\class E28 { cmp(o: Expr): number { return 0; } }
        \\class E29 { cmp(o: Expr): number { return 0; } }
        \\class E30 { cmp(o: Expr): number { return 0; } }
        \\class E31 { cmp(o: Expr): number { return 0; } }
        \\class E32 { cmp(o: Expr): number { return 0; } }
        \\class E33 { cmp(o: Expr): number { return 0; } }
        \\type Expr = E0 | E1 | E2 | E3 | E4 | E5 | E6 | E7 | E8 | E9 | E10 | E11 | E12 | E13 |
        \\    E14 | E15 | E16 | E17 | E18 | E19 | E20 | E21 | E22 | E23 | E24 | E25 | E26 | E27 |
        \\    E28 | E29 | E30 | E31 | E32 | E33;
        \\
    ;

    const ctor_proto =
        \\function Observer(value) {
        \\    this.value = value;
        \\    this.walk(value);
        \\}
        \\Observer.prototype.walk = function (obj) {
        \\    observe(obj.child);
        \\};
        \\function observe(value) {
        \\    return new Observer(value);
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .typescript, wide_union, &.{.{ 1, 42 }});
    try testing.expect_anchors(no_recursion, .javascript, ctor_proto, &.{
        .{ 1, 1 },
        .{ 8, 1 },
        .{ 5, 1 },
    });
}

const field_call_class_head =
    \\class {s} {{
    \\    constructor(other: {s}) {{
    \\
;

const field_call_classes = [_][]const u8{ "Ant", "Bee", "Cat" };

const field_call_members =
    \\    }
    \\
    \\    first() {
    \\        return () => this.alpha();
    \\    }
    \\
    \\    second(other: Ant) {
    \\        const held = () => other.beta();
    \\
    \\        return held;
    \\    }
    \\
    \\    run(other: Bee | Cat) {
    \\        other.alpha();
    \\        this.beta();
    \\        this["alpha"]();
    \\    }
    \\}
    \\
    \\
;

const field_call_programs_max: u32 = 64;

const field_call_statements = [_][]const u8{
    "other.alpha = other.first();",
    "this.alpha = make(this);",
    "this.alpha = this.first();",
    "this.beta = this.second(other);",
    "this.gamma = this.second(other);",
    "this['alpha'] = this.second(other);",
};

const field_call_tail =
    \\function make(other: Bee) {
    \\    return () => other.alpha();
    \\}
    \\
;

test "a field call found through the index agrees with a scan of every assignment" {
    const gpa = std.testing.allocator;
    var edge_count: u32 = 0;
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);

    for (0..field_call_programs_max) |_| {
        const source = try field_call_source(gpa, random.random());
        defer gpa.free(source);

        errdefer std.debug.print("{s}\n", .{source});

        var fixture: testing.Fixture = undefined;

        try fixture.init(.typescript, source);
        defer fixture.deinit();

        const context = &fixture.context;
        var rows: [no_recursion_field_calls.row_count_max]FieldCalls.Row = undefined;
        var indexed: ExtraGraph = .{};
        var scanned: ExtraGraph = .{};

        edges_collect_within(context, &indexed, &rows);
        edges_collect_within(context, &scanned, rows[0..1]);

        std.sort.pdq(no_recursion.ExtraEdge, indexed.edges[0..indexed.edge_count], {}, edge_less);
        std.sort.pdq(no_recursion.ExtraEdge, scanned.edges[0..scanned.edge_count], {}, edge_less);

        try std.testing.expectEqualSlices(
            no_recursion.ExtraEdge,
            scanned.edges[0..scanned.edge_count],
            indexed.edges[0..indexed.edge_count],
        );

        edge_count += indexed.edge_count;
    }

    try std.testing.expect(edge_count >= field_call_programs_max);
}

fn edge_less(_: void, left: no_recursion.ExtraEdge, right: no_recursion.ExtraEdge) bool {
    if (left.call.offset != right.call.offset) return left.call.offset < right.call.offset;
    if (left.source != right.source) return left.source < right.source;
    return left.target < right.target;
}

fn field_call_source(gpa: std.mem.Allocator, random: std.Random) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    for (field_call_classes) |name| {
        const other = field_call_classes[random.uintLessThan(u32, field_call_classes.len)];

        try source.print(gpa, field_call_class_head, .{ name, other });

        for (0..random.intRangeAtMost(u32, 1, field_call_statements.len)) |_| {
            const chosen = random.uintLessThan(u32, field_call_statements.len);

            try source.print(gpa, "        {s}\n", .{field_call_statements[chosen]});
        }

        try source.appendSlice(gpa, field_call_members);
    }

    try source.appendSlice(gpa, field_call_tail);

    return source.toOwnedSlice(gpa);
}
