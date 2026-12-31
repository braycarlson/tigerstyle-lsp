const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const assert_return_value_checks = @import("assert_return_value_checks.zig");
const assert_return_value_declared = @import("assert_return_value_declared.zig");
const assert_return_value_languages = @import("assert_return_value_languages.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Extent = NameUses.Extent;
const JsKind = scylla.javascript.Kind;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const NameUses = @import("../name_uses.zig");
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

pub const ReturnOptions = struct {
    body: View,
    name: []const u8,
    node: View,
    spelled: []const u8,
};

pub const ExpressionOptions = struct {
    name: []const u8,
    spelled: []const u8,
};

const AssertWindow = struct {
    after: ?u32 = null,
    before: u32,
};

const AugmentedOp = enum {
    arithmetic,
    logical,
    other,
};

const BinaryOp = enum {
    arithmetic,
    comparison,
    logical,
    other,
    plus,
};

const BoundScope = struct {
    block: JsView,
    owner: View,
    site: View,
};

const EvalFrame = struct {
    node: JsView,
    numeric_context: bool,
};

const Path = struct {
    count: u32,
    segments: [path_segment_count_max][]const u8,
};

const PatternStep = union(enum) {
    array_slot: u32,
    object_key: []const u8,
};

const PatternWork = struct {
    default_computed: bool,
    node: JsView,
    parent: ?u8,
    step: ?PatternStep,
};

const PatternMatch = struct {
    default_computed: bool,
    depth: u32,
    steps: [pattern_depth_max]PatternStep,
};

const SteppedPath = struct {
    path: Path,
    stepped: bool,
};

const StringCont = struct {
    kind: enum { both, either },
    other: JsView,
};

const TransparentCall = enum {
    math,
    none,
    numeric,
};

const UnaryOp = enum {
    arithmetic,
    non_numeric,
    other,
};

const Write = struct {
    computed: bool,
    conditional: bool,
    declares: bool,
    offset: u32,
};

const constant_names = [_][]const u8{
    "Infinity",
    "NaN",
    "false",
    "null",
    "true",
    "undefined",
};

const eval_stack_max: u32 = 128;
const eval_steps_max: u32 = 4_096;
const numeric_call_names = [_][]const u8{ "BigInt", "Number", "parseFloat", "parseInt" };
const numeric_number_methods = [_][]const u8{ "parseFloat", "parseInt" };
const path_segment_count_max: u32 = 8;
const pattern_depth_max: u32 = 8;
const pattern_work_max: u32 = 64;
const unwrap_depth_max: u32 = 32;

pub fn is_augmented_lambda(node: View) bool {
    assert(node.index() < node.node_count());

    if (node != .javascript) return false;
    if (node.category() != .lambda) return false;

    const unwrapped = support.unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return false;
    if (parent != .javascript) return false;

    assert(parent.index() < unwrapped.index());

    return parent.javascript.kind() == .augmented_assignment_expression and
        !parent.javascript.holds(.question_question_equal) and
        !parent.javascript.holds(.bar_bar_equal) and
        !parent.javascript.holds(.ampersand_ampersand_equal);
}

pub fn aliased_type(context: *const Context, name: []const u8) ?[]const u8 {
    assert(context.front.language == .typescript);
    assert(name.len <= context.source.len);

    if (name.len == 0) return null;

    var aliases = context.nodes().nodes_of(&.{ .category = .declaration, .name = name });

    for (0..context.front.node_count()) |_| {
        const held = aliases.next() orelse break;
        if (held != .javascript) continue;
        if (held.javascript.kind() != .type_alias_declaration) continue;
        if (!is_file_level_declaration(held.javascript)) continue;

        if (type_alias_value(context, held.javascript, name)) |value| return value;
    }

    return null;
}

pub fn report_expression_body(
    context: *const Context,
    sink: *Sink,
    arrow: JsView,
    options: *const ExpressionOptions,
) void {
    assert(arrow.kind() == .arrow_function);
    assert(options.name.len <= context.source.len);
    assert(options.spelled.len <= context.source.len);

    const body_expression = arrow.children().last() orelse return;

    assert(body_expression.index() > arrow.index());

    switch (body_expression.kind()) {
        .formal_parameters, .statement_block, .type_annotation => return,
        else => {},
    }

    if (is_opaque_expression(body_expression)) return;

    const expression = unwrap_value_expression(body_expression);

    if (is_opaque_expression(expression)) return;
    if (is_literal_or_constant(context, expression)) return;

    const scope: BoundScope = .{
        .block = body_expression,
        .owner = .{ .javascript = arrow },
        .site = .{ .javascript = body_expression },
    };

    const computed = is_computed(context, expression, false);
    const name = returned_name(options.spelled, expression);
    const write_offset: ?u32 = if (computed) null else bound_to_computation(context, scope, name);

    if (!computed) {
        if (write_offset == null) return;
    }

    const window: AssertWindow = .{ .after = write_offset, .before = expression.span().offset };

    if (computed) {
        if (restates_bound(context, scope, expression, window)) return;
    } else {
        if (is_checked_value(context, body_expression.span(), scope.owner, name, window)) return;
    }

    if (asserted_before_sequence_tail(context, &.{
        .expression = expression,
        .raw_value = body_expression,
    })) return;

    if (names_error(context, expression)) {
        if (can_carry_error(context, options.spelled)) return;
    }

    report_value(sink, body_expression.span(), options.name);
}

pub fn report_returns(context: *const Context, sink: *Sink, options: *const ReturnOptions) void {
    assert(options.body == .javascript);
    assert(options.node == .javascript);
    assert(options.body.category() == .block);

    const outer = options.body.span();
    const positions = assert_return_value_checks.nodes_inside(context, .@"return", options.body);

    for (positions) |position| {
        const statement = context.view(position);
        const held = statement.span();

        assert(statement == .javascript);
        assert(statement.category() == .@"return");

        if (!covers(.{ .inner = held, .outer = outer })) continue;

        const enclosing = statement.enclosing_function() orelse continue;
        if (enclosing.index() != options.node.index()) continue;

        const raw_value = statement.javascript.child_first() orelse continue;
        const expression = unwrap_value_expression(raw_value);

        if (is_opaque_expression(expression)) continue;
        if (is_literal_or_constant(context, expression)) continue;

        const scope: BoundScope = .{
            .block = options.body.javascript,
            .owner = options.node,
            .site = statement,
        };

        const computed = is_computed(context, expression, false);
        const name = returned_name(options.spelled, expression);

        const write_offset: ?u32 = if (computed)
            null
        else
            bound_to_computation(context, scope, name);

        if (!computed) {
            if (write_offset == null) continue;
        }

        const window: AssertWindow = .{ .after = write_offset, .before = held.offset };

        if (computed) {
            if (restates_bound(context, scope, expression, window)) continue;
        } else {
            if (is_checked_value(context, outer, options.node, name, window)) continue;
            if (declared_from_a_bound(context, scope, name, write_offset.?)) continue;
        }

        if (asserted_before_statement(context, &.{
            .expression = expression,
            .statement = statement.javascript,
        })) continue;

        if (asserted_before_sequence_tail(context, &.{
            .expression = expression,
            .raw_value = raw_value,
        })) continue;

        if (names_error(context, expression)) {
            if (can_carry_error(context, options.spelled)) continue;
        }

        report_value(sink, held, options.name);
    }
}

fn returned_name(spelled: []const u8, expression: JsView) JsView {
    assert(expression.index() < expression.node_count());
    assert(spelled.len <= std.math.maxInt(u32));

    if (spelled.len == 0) return expression;

    return unwrap_slots(expression);
}

pub fn is_file_level_declaration(node: JsView) bool {
    assert(node.index() < node.node_count());

    const parent = node.parent() orelse return false;

    assert(parent.index() < node.index());

    if (parent.kind() == .program) return true;
    if (parent.kind() != .export_statement) return false;

    const above = parent.parent() orelse return false;

    return above.kind() == .program;
}

fn type_alias_value(context: *const Context, node: JsView, name: []const u8) ?[]const u8 {
    assert(node.kind() == .type_alias_declaration);
    assert(name.len > 0);

    const alias_name = node.child_first_of(.type_identifier) orelse return null;
    if (!std.mem.eql(u8, context.span_text(alias_name.span()), name)) return null;
    if (node.child_first_of(.type_parameters) != null) return null;

    const value = node.children().last() orelse return null;
    if (value.index() <= alias_name.index()) return null;

    const text = scan.trim_ascii(context.span_text(value.span()));
    if (text.len == 0) return null;
    if (std.mem.eql(u8, text, name)) return null;
    return text;
}

fn unwrap_value_expression(raw: JsView) JsView {
    assert(raw.index() < raw.node_count());

    var current = raw;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .parenthesized_expression, .non_null_expression, .satisfies_expression => {
                current = current.child_first() orelse break;
            },
            .sequence_expression => {
                current = current.children().last() orelse break;
            },
            .assignment_expression => {
                current = current.child_at(1) orelse break;
            },
            else => break,
        }
    }

    assert(current.index() >= raw.index());

    return current;
}

fn unwrap_slots(raw: JsView) JsView {
    assert(raw.index() < raw.node_count());

    var current = raw;

    for (0..unwrap_depth_max) |_| {
        const inner = unwrap_cast_and_grouping(unwrap_value_expression(current));
        if (inner.index() == current.index()) break;

        current = inner;
    }

    assert(current.index() >= raw.index());

    return current;
}

fn unwrap_parens_only(raw: JsView) JsView {
    assert(raw.index() < raw.node_count());

    var current = raw;

    for (0..unwrap_depth_max) |_| {
        if (current.kind() != .parenthesized_expression) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= raw.index());

    return current;
}

fn unwrap_grouping(raw: JsView) JsView {
    assert(raw.index() < raw.node_count());

    var current = raw;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .parenthesized_expression, .non_null_expression, .satisfies_expression => {
                current = current.child_first() orelse break;
            },
            else => break,
        }
    }

    assert(current.index() >= raw.index());

    return current;
}

fn unwrap_cast_and_grouping(raw: JsView) JsView {
    assert(raw.index() < raw.node_count());

    var current = raw;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .parenthesized_expression,
            .non_null_expression,
            .satisfies_expression,
            .as_expression,
            => {
                current = current.child_first() orelse break;
            },
            .type_assertion => {
                const operand = type_assertion_operand(current) orelse break;
                current = operand;
            },
            else => break,
        }
    }

    assert(current.index() >= raw.index());

    return current;
}

fn type_assertion_operand(node: JsView) ?JsView {
    assert(node.kind() == .type_assertion);
    assert(node.index() < node.node_count());

    const first = node.child_first() orelse return null;
    const last = node.children().last() orelse return null;
    if (last.index() == first.index()) return null;
    return last;
}

fn is_opaque_expression(node: JsView) bool {
    assert(node.index() < node.node_count());

    const inner = unwrap_grouping(node);

    assert(inner.index() >= node.index());

    return switch (inner.kind()) {
        .array,
        .arrow_function,
        .class,
        .function_expression,
        .generator_function,
        .jsx_element,
        .jsx_self_closing_element,
        .new_expression,
        .object,
        => true,
        else => false,
    };
}

fn is_computed(context: *const Context, root: JsView, numeric_initial: bool) bool {
    assert(root.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var stack: [eval_stack_max]EvalFrame = undefined;
    var count: u32 = 1;

    stack[0] = .{ .node = root, .numeric_context = numeric_initial };

    for (0..eval_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const frame = stack[count];

        if (eval_step(context, frame, &stack, &count)) return true;
    }

    return false;
}

fn eval_step(
    context: *const Context,
    frame: EvalFrame,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) bool {
    assert(frame.node.index() < frame.node.node_count());
    assert(count.* <= eval_stack_max);

    const node = frame.node;
    const numeric = frame.numeric_context;

    switch (node.kind()) {
        .parenthesized_expression,
        .non_null_expression,
        .satisfies_expression,
        .await_expression,
        .yield_expression,
        .instantiation_expression,
        .spread_element,
        .template_substitution,
        => push_optional_eval(stack, count, node.child_first(), numeric),
        .sequence_expression => push_optional_eval(stack, count, node.children().last(), numeric),
        .assignment_expression => push_optional_eval(stack, count, node.child_at(1), numeric),
        .augmented_assignment_expression => {
            return eval_augmented(context, frame, stack, count);
        },
        .ternary_expression => push_ternary_arms(node, numeric, stack, count),
        .as_expression => return eval_as_expression(context, frame, stack, count),
        .type_assertion => return eval_type_assertion(context, frame, stack, count),
        .update_expression => return true,
        .unary_expression => return eval_unary(context, node),
        .binary_expression => return eval_binary(context, frame, stack, count),
        .member_expression, .subscript_expression => {},
        .call_expression => eval_call(context, node, stack, count),
        .template_string => {
            if (numeric) push_template_holes(node, stack, count);
        },
        else => {},
    }

    return false;
}

fn eval_as_expression(
    context: *const Context,
    frame: EvalFrame,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) bool {
    const node = frame.node;

    assert(node.kind() == .as_expression);
    assert(node.span().end() <= context.source.len);

    const operand = node.child_first() orelse return false;
    const type_node = node.children().last() orelse return false;
    if (type_node.index() == operand.index()) return false;

    const target = scan.trim_ascii(context.span_text(type_node.span()));

    return eval_cast(
        context,
        .{ .node = operand, .numeric_context = frame.numeric_context },
        target,
        stack,
        count,
    );
}

fn eval_cast(
    context: *const Context,
    operand: EvalFrame,
    target: []const u8,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) bool {
    assert(operand.node.span().end() <= context.source.len);
    assert(count.* <= eval_stack_max);

    if (operand.numeric_context) return names_a_value(context, operand.node);
    if (target.len == 0) return false;

    if (assert_return_value.is_typescript_numeric_type(context, target, false)) {
        return names_a_value(context, operand.node);
    }

    if (returns_a_number(context, operand.node)) push_eval(stack, count, operand);
    return false;
}

fn returns_a_number(context: *const Context, node: JsView) bool {
    assert(node.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .typescript) return false;

    const owner = context.function_at(node.span().offset) orelse return false;
    const function = owner.as_function() orelse return false;

    const spelled = if (support.returns_span(context, function)) |span|
        context.span_text(span)
    else
        assert_return_value_languages.bound_lambda_return_type(context, owner) orelse return false;
    if (spelled.len == 0) return false;

    const promised = assert_return_value_languages.is_async_javascript_function(owner);

    return assert_return_value.is_typescript_numeric_type(context, spelled, promised);
}

fn eval_type_assertion(
    context: *const Context,
    frame: EvalFrame,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) bool {
    assert(frame.node.span().end() <= context.source.len);

    const node = frame.node;

    assert(node.kind() == .type_assertion);

    const raw_type = node.child_first() orelse return false;
    const type_node = if (raw_type.kind() == .type_arguments)
        raw_type.child_first() orelse raw_type
    else
        raw_type;
    const operand = type_assertion_operand(node) orelse return false;
    var target = scan.trim_ascii(context.span_text(type_node.span()));

    if (target.len >= 2) {
        if (target[0] == '<') {
            if (target[target.len - 1] == '>') {
                target = scan.trim_ascii(target[1 .. target.len - 1]);
            }
        }
    }

    return eval_cast(
        context,
        .{ .node = operand, .numeric_context = frame.numeric_context },
        target,
        stack,
        count,
    );
}

fn push_optional_eval(
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
    child: ?JsView,
    numeric: bool,
) void {
    assert(count.* <= eval_stack_max);

    const held = child orelse return;

    assert(held.index() < held.node_count());

    push_eval(stack, count, .{ .node = held, .numeric_context = numeric });
}

fn push_ternary_arms(
    node: JsView,
    numeric: bool,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) void {
    assert(node.kind() == .ternary_expression);
    assert(count.* <= eval_stack_max);

    if (node.child_at(1)) |consequent| {
        push_eval(stack, count, .{ .node = consequent, .numeric_context = numeric });
    }

    if (node.child_at(2)) |alternate| {
        push_eval(stack, count, .{ .node = alternate, .numeric_context = numeric });
    }
}

fn push_eval(stack: *[eval_stack_max]EvalFrame, count: *u32, frame: EvalFrame) void {
    assert(count.* <= eval_stack_max);
    assert(frame.node.index() < frame.node.node_count());

    if (count.* == eval_stack_max) return;

    stack[count.*] = frame;
    count.* += 1;
}

fn push_template_holes(
    node: JsView,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) void {
    assert(node.kind() == .template_string);
    assert(count.* <= eval_stack_max);

    var holes = node.children_of(.template_substitution);

    for (0..holes.remaining) |_| {
        const hole = holes.next() orelse break;
        const inner = hole.child_first() orelse continue;

        push_eval(stack, count, .{ .node = inner, .numeric_context = false });
    }
}

fn eval_augmented(
    context: *const Context,
    frame: EvalFrame,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) bool {
    const node = frame.node;

    assert(node.kind() == .augmented_assignment_expression);
    assert(count.* <= eval_stack_max);

    return switch (augmented_operator(node)) {
        .arithmetic => frame.numeric_context or !appends_a_string(context, node),
        .logical => {
            if (node.child_at(1)) |rhs| {
                push_eval(stack, count, .{
                    .node = rhs,
                    .numeric_context = frame.numeric_context,
                });
            }

            return false;
        },
        .other => false,
    };
}

fn appends_a_string(context: *const Context, node: JsView) bool {
    assert(node.kind() == .augmented_assignment_expression);
    assert(node.span().end() <= context.source.len);

    if (!node.holds(.plus_equal)) return false;

    const target = node.child_at(0) orelse return false;
    const appended = node.child_at(1) orelse return false;

    return plus_is_string(context, target) or plus_is_string(context, appended);
}

fn eval_unary(context: *const Context, node: JsView) bool {
    assert(node.kind() == .unary_expression);
    assert(node.span().end() <= context.source.len);

    return switch (unary_operator(node)) {
        .arithmetic => {
            const operand = node.child_first() orelse return false;
            return names_a_value(context, operand);
        },
        .non_numeric, .other => false,
    };
}

fn eval_binary(
    context: *const Context,
    frame: EvalFrame,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) bool {
    assert(frame.node.kind() == .binary_expression);
    assert(count.* <= eval_stack_max);

    const node = frame.node;
    const lhs = node.child_at(0) orelse return false;
    const rhs = node.child_at(1) orelse return false;

    return switch (binary_operator(node)) {
        .comparison, .other => false,
        .logical => {
            push_eval(stack, count, .{ .node = lhs, .numeric_context = frame.numeric_context });
            push_eval(stack, count, .{ .node = rhs, .numeric_context = frame.numeric_context });

            return false;
        },
        .plus => {
            if (!frame.numeric_context) {
                if (plus_is_string(context, node)) return false;
            }

            return names_a_value(context, lhs) or names_a_value(context, rhs);
        },
        .arithmetic => names_a_value(context, lhs) or names_a_value(context, rhs),
    };
}

fn eval_call(
    context: *const Context,
    node: JsView,
    stack: *[eval_stack_max]EvalFrame,
    count: *u32,
) void {
    assert(node.kind() == .call_expression);
    assert(count.* <= eval_stack_max);

    const transparent = transparent_call_kind(context, node);
    if (transparent == .none) return;

    const arguments = node.child_first_of(.arguments) orelse return;
    const numeric_arguments = transparent == .numeric;
    var items = arguments.children();

    for (0..items.remaining) |_| {
        const argument = items.next() orelse break;

        push_eval(stack, count, .{ .node = argument, .numeric_context = numeric_arguments });
    }
}

fn transparent_call_kind(context: *const Context, call: JsView) TransparentCall {
    assert(call.kind() == .call_expression);
    assert(call.span().end() <= context.source.len);

    if (call.child_first_of(.arguments) == null) return .none;

    const raw_callee = call.child_first() orelse return .none;
    const callee = unwrap_grouping(raw_callee);

    if (callee.kind() == .identifier_node) {
        const text = context.span_text(callee.span());
        if (scan.word_in(&numeric_call_names, text)) return .numeric;
        return .none;
    }

    if (callee.kind() != .member_expression) return .none;

    const member = callee.as_member() orelse return .none;
    const raw_object = member.object() orelse return .none;
    const object = unwrap_grouping(raw_object);
    if (object.kind() != .identifier_node) return .none;

    const receiver = context.span_text(object.span());
    if (std.mem.eql(u8, receiver, "Math")) return .math;
    if (!std.mem.eql(u8, receiver, "Number")) return .none;

    const property = member.property() orelse return .none;
    const method = context.span_text(property.span());
    if (scan.word_in(&numeric_number_methods, method)) return .numeric;
    return .none;
}

fn plus_is_string(context: *const Context, root: JsView) bool {
    assert(root.span().end() <= context.source.len);
    assert(root.index() < root.node_count());

    var stack: [eval_stack_max]StringCont = undefined;
    var depth: u32 = 0;
    var current: ?JsView = root;
    var result = false;

    for (0..eval_steps_max) |_| {
        if (current) |raw| {
            if (!plus_string_visit(context, raw, &stack, &depth, &current, &result)) return false;

            continue;
        }

        if (depth == 0) return result;

        depth -= 1;

        const cont = stack[depth];

        switch (cont.kind) {
            .either => if (!result) {
                current = cont.other;
            },
            .both => if (result) {
                current = cont.other;
            },
        }
    }

    return false;
}

fn plus_string_visit(
    context: *const Context,
    raw: JsView,
    stack: *[eval_stack_max]StringCont,
    depth: *u32,
    current: *?JsView,
    result: *bool,
) bool {
    assert(raw.index() < raw.node_count());
    assert(depth.* <= eval_stack_max);

    const node = unwrap_grouping(raw);

    switch (node.kind()) {
        .string_node, .template_string => {
            result.* = true;
            current.* = null;
        },
        .identifier_node => {
            result.* = context.front.language == .typescript and
                assert_return_value_languages.is_string_typed_parameter(
                    context,
                    node.span().offset,
                    context.span_text(node.span()),
                );
            current.* = null;
        },
        .binary_expression => return plus_string_binary(node, stack, depth, current, result),
        .ternary_expression => return plus_string_ternary(node, stack, depth, current, result),
        else => {
            result.* = false;
            current.* = null;
        },
    }

    return true;
}

fn plus_string_binary(
    node: JsView,
    stack: *[eval_stack_max]StringCont,
    depth: *u32,
    current: *?JsView,
    result: *bool,
) bool {
    assert(node.kind() == .binary_expression);
    assert(depth.* <= eval_stack_max);

    if (binary_operator(node) != .plus) {
        result.* = false;
        current.* = null;

        return true;
    }

    const lhs = node.child_at(0) orelse {
        result.* = false;
        current.* = null;

        return true;
    };

    if (node.child_at(1)) |rhs| {
        if (depth.* == eval_stack_max) return false;

        stack[depth.*] = .{ .kind = .either, .other = rhs };
        depth.* += 1;
    }

    current.* = lhs;

    return true;
}

fn plus_string_ternary(
    node: JsView,
    stack: *[eval_stack_max]StringCont,
    depth: *u32,
    current: *?JsView,
    result: *bool,
) bool {
    assert(node.kind() == .ternary_expression);
    assert(depth.* <= eval_stack_max);

    const consequent = node.child_at(1) orelse {
        result.* = false;
        current.* = null;

        return true;
    };
    const alternate = node.child_at(2) orelse {
        result.* = false;
        current.* = null;

        return true;
    };

    if (depth.* == eval_stack_max) return false;

    stack[depth.*] = .{ .kind = .both, .other = alternate };
    depth.* += 1;
    current.* = consequent;

    return true;
}

fn push_view(stack: *[eval_stack_max]JsView, count: *u32, node: JsView) void {
    assert(count.* <= eval_stack_max);
    assert(node.index() < node.node_count());

    if (count.* == eval_stack_max) return;

    stack[count.*] = node;
    count.* += 1;
}

fn names_a_value(context: *const Context, root: JsView) bool {
    assert(root.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var stack: [eval_stack_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..eval_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        if (names_value_step(context, stack[count], &stack, &count)) return true;
    }

    return false;
}

fn names_value_step(
    context: *const Context,
    node: JsView,
    stack: *[eval_stack_max]JsView,
    count: *u32,
) bool {
    assert(node.index() < node.node_count());
    assert(count.* <= eval_stack_max);

    switch (node.kind()) {
        .identifier_node, .private_identifier, .property_identifier => {
            return !scan.word_in(&constant_names, context.span_text(node.span()));
        },
        .augmented_assignment_expression,
        .call_expression,
        .member_expression,
        .super,
        .this,
        .update_expression,
        => return true,
        .as_expression,
        .await_expression,
        .non_null_expression,
        .parenthesized_expression,
        .satisfies_expression,
        .subscript_expression,
        .template_substitution,
        .unary_expression,
        .yield_expression,
        => {
            if (node.child_first()) |child| push_view(stack, count, child);

            return false;
        },
        .type_assertion => {
            if (type_assertion_operand(node)) |operand| push_view(stack, count, operand);

            return false;
        },
        .sequence_expression => {
            if (node.children().last()) |last| push_view(stack, count, last);

            return false;
        },
        .assignment_expression => {
            if (node.child_at(1)) |rhs| push_view(stack, count, rhs);

            return false;
        },
        .binary_expression => {
            if (node.child_at(0)) |lhs| push_view(stack, count, lhs);
            if (node.child_at(1)) |rhs| push_view(stack, count, rhs);

            return false;
        },
        .ternary_expression => {
            if (node.child_at(0)) |cond| push_view(stack, count, cond);
            if (node.child_at(1)) |consequent| push_view(stack, count, consequent);
            if (node.child_at(2)) |alternate| push_view(stack, count, alternate);

            return false;
        },
        .template_string => {
            push_template_hole_views(node, stack, count);

            return false;
        },
        else => return false,
    }
}

fn push_template_hole_views(node: JsView, stack: *[eval_stack_max]JsView, count: *u32) void {
    assert(node.kind() == .template_string);
    assert(count.* <= eval_stack_max);

    var holes = node.children_of(.template_substitution);

    for (0..holes.remaining) |_| {
        const hole = holes.next() orelse break;
        if (hole.child_first()) |inner| push_view(stack, count, inner);
    }
}

fn binary_operator(node: JsView) BinaryOp {
    assert(node.kind() == .binary_expression);
    assert(node.index() < node.node_count());

    var positions = node.positions();
    var greater_count: u32 = 0;

    for (0..node.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = node.token_kind(position);
        if (kind == .comment) continue;

        switch (kind) {
            .greater => greater_count += 1,
            .equal_equal,
            .equal_equal_equal,
            .bang_equal,
            .bang_equal_equal,
            .less,
            .less_equal,
            .greater_equal,
            .in_keyword,
            .instanceof_keyword,
            => return .comparison,
            .ampersand_ampersand, .bar_bar, .question_question => return .logical,
            .plus => return .plus,
            .minus,
            .star,
            .slash,
            .percent,
            .star_star,
            .less_less,
            .greater_greater,
            .greater_greater_greater,
            .ampersand,
            .bar,
            .caret,
            => return .arithmetic,
            else => {},
        }
    }

    if (greater_count == 1) return .comparison;
    if (greater_count >= 2) return .arithmetic;
    return .other;
}

fn augmented_operator(node: JsView) AugmentedOp {
    assert(node.kind() == .augmented_assignment_expression);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..node.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = node.token_kind(position);
        if (kind == .comment) continue;

        switch (kind) {
            .ampersand_ampersand_equal,
            .bar_bar_equal,
            .question_question_equal,
            => return .logical,
            .plus_equal,
            .minus_equal,
            .star_equal,
            .slash_equal,
            .percent_equal,
            .star_star_equal,
            .less_less_equal,
            .greater_greater_equal,
            .greater_greater_greater_equal,
            .ampersand_equal,
            .bar_equal,
            .caret_equal,
            => return .arithmetic,
            else => {},
        }
    }

    return .other;
}

fn unary_operator(node: JsView) UnaryOp {
    assert(node.kind() == .unary_expression);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..node.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = node.token_kind(position);
        if (kind == .comment) continue;

        switch (kind) {
            .plus, .minus, .tilde => return .arithmetic,
            .bang, .typeof_keyword, .void_keyword, .delete_keyword => return .non_numeric,
            else => {},
        }
    }

    return .other;
}

fn is_literal_or_constant(context: *const Context, expression: JsView) bool {
    assert(expression.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return switch (expression.kind()) {
        .false,
        .null,
        .number_node,
        .regex_node,
        .string_node,
        .template_string,
        .true,
        .undefined,
        => true,
        .identifier_node => scan.word_in(&constant_names, context.span_text(expression.span())),
        else => false,
    };
}

fn is_checked_value(
    context: *const Context,
    search: Span,
    owner: View,
    expression: JsView,
    window: AssertWindow,
) bool {
    assert(search.end() <= context.source.len);
    assert(expression.span().end() <= context.source.len);
    assert(window.before <= context.source.len);

    if (is_literal_or_constant(context, expression)) return true;
    if (expression.kind() != .identifier_node) return false;

    const name = context.span_text(expression.span());
    const path = single_path(name);

    return asserted_path_in_span(context, search, owner, &path, window);
}

fn single_path(name: []const u8) Path {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    var path: Path = .{ .count = 1, .segments = undefined };

    path.segments[0] = name;

    return path;
}

fn restates_bound(
    context: *const Context,
    scope: BoundScope,
    expression: JsView,
    window: AssertWindow,
) bool {
    assert(expression.span().end() <= context.source.len);
    assert(scope.block.span().end() <= context.source.len);
    if (window.after) |after| assert(after <= context.source.len);

    const search = scope.block.span();
    const parsed = stepped_path_of(context, expression) orelse return false;

    assert(parsed.path.count > 0);

    const fresh: AssertWindow = .{
        .after = window.after orelse latest_write_offset(context, scope, &parsed.path),
        .before = window.before,
    };

    if (asserted_path_in_span(context, search, scope.owner, &parsed.path, fresh)) {
        return true;
    }

    if (parsed.stepped) return false;
    if (parsed.path.count > 1) return false;
    return bounded_by_loop(context, scope.site, parsed.path.segments[0]);
}

fn declared_from_a_bound(
    context: *const Context,
    scope: BoundScope,
    name: JsView,
    written_at: u32,
) bool {
    assert(name.kind() == .identifier_node);
    assert(scope.site.span().contains(name.span().offset));
    assert(written_at < name.span().offset);

    const binding = assert_return_value_declared.binding_of(context, name.span()) orelse {
        return false;
    };

    const declared = assert_return_value_declared.declaration_at(context, .{
        .binding = binding,
        .written_at = written_at,
    }) orelse return false;

    if (declared.javascript.kind() != .variable_declarator) return false;

    const text = context.span_text(name.span());
    const value = declared_value(context, declared.javascript, text) orelse return false;
    if (assert_return_value_declared.is_written_again(context, binding, declared)) return false;

    if (!executes_before_site(
        .{ .block = scope.block, .node = declared.javascript },
        scope.site.span(),
    )) return false;

    return restates_bound(
        context,
        .{ .block = scope.block, .owner = scope.owner, .site = declared },
        value,
        .{ .before = written_at },
    );
}

fn latest_write_offset(context: *const Context, scope: BoundScope, path: *const Path) ?u32 {
    assert(scope.block.span().end() <= context.source.len);
    assert(path.count > 0);

    const outer = scope.block.span();
    const target = scope.site.span();
    const name = path.segments[0];
    const extent = Extent.of(outer).clipped(.{ .before = target.offset });
    var writes = context.uses().writes(context, name, extent);

    for (0..writes.remaining()) |_| {
        const node = context.view(writes.next_last() orelse break);
        if (node != .javascript) continue;
        if (!covers(.{ .inner = node.span(), .outer = outer })) continue;

        const declares = writes_path(context, node.javascript, path) orelse continue;
        const node_owner = context.function_at(node.span().offset);
        if (!same_function(&.{ .left = scope.owner, .right = node_owner })) continue;

        if (!write_reaches_site(
            context,
            .{ .block = scope.block, .node = node.javascript, .owner = scope.owner },
            target,
            &.{ .declares = declares, .name = name },
        )) continue;

        if (leaves_before_site(node.javascript, target)) continue;
        return node.span().offset;
    }

    return null;
}

fn writes_path(context: *const Context, node: JsView, path: *const Path) ?bool {
    assert(node.span().end() <= context.source.len);
    assert(path.count > 0);

    switch (node.kind()) {
        .assignment_expression, .augmented_assignment_expression, .update_expression => {},
        .variable_declarator => {
            if (write_to_name(context, node, path.segments[0]) == null) return null;
            return true;
        },
        else => return null,
    }

    if (write_to_name(context, node, path.segments[0]) != null) return false;

    const target = node.child_first() orelse return null;
    const written = parse_path(context, target) orelse return null;
    if (written.count > path.count) return null;

    for (written.segments[0..written.count], path.segments[0..written.count]) |left, right| {
        if (!std.mem.eql(u8, left, right)) return null;
    }

    return false;
}

fn leaves_before_site(node: JsView, target: Span) bool {
    assert(node.index() < node.node_count());
    assert(target.length > 0);

    var current = node;

    for (0..node.index()) |_| {
        const parent = current.parent() orelse return false;
        if (covers(.{ .inner = target, .outer = parent.span() })) return false;

        if (parent.kind() == .statement_block) {
            if (parent.children().last()) |last| {
                switch (last.kind()) {
                    .break_statement,
                    .continue_statement,
                    .return_statement,
                    .throw_statement,
                    => return true,
                    else => {},
                }
            }
        }

        current = parent;
    }

    return false;
}

fn stepped_path_of(context: *const Context, expression: JsView) ?SteppedPath {
    assert(expression.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const core = unwrap_cast_and_grouping(expression);

    if (parse_path(context, core)) |path| return .{ .path = path, .stepped = false };
    if (core.kind() != .binary_expression) return null;

    const operator = step_operator(core) orelse return null;
    const raw_lhs = core.child_at(0) orelse return null;
    const raw_rhs = core.child_at(1) orelse return null;
    const lhs = unwrap_cast_and_grouping(raw_lhs);
    const rhs = unwrap_cast_and_grouping(raw_rhs);

    if (rhs.kind() == .number_node) {
        if (parse_path(context, lhs)) |path| return .{ .path = path, .stepped = true };
    }

    if (operator == .plus) {
        if (lhs.kind() == .number_node) {
            if (parse_path(context, rhs)) |path| return .{ .path = path, .stepped = true };
        }
    }

    return null;
}

fn step_operator(node: JsView) ?JsKind {
    assert(node.kind() == .binary_expression);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..node.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = node.token_kind(position);
        if (kind == .comment) continue;

        return switch (kind) {
            .minus, .plus => kind,
            else => null,
        };
    }

    return null;
}

fn parse_path(context: *const Context, raw: JsView) ?Path {
    assert(raw.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var reverse: [path_segment_count_max][]const u8 = undefined;
    var count: u32 = 0;
    var current = unwrap_cast_and_grouping(raw);

    for (0..path_segment_count_max) |_| {
        if (current.kind() == .member_expression) {
            const member = current.as_member() orelse return null;
            const property = member.property() orelse return null;

            switch (property.kind()) {
                .identifier_node, .property_identifier => {},
                else => return null,
            }

            if (count == path_segment_count_max) return null;

            reverse[count] = context.span_text(property.span());
            count += 1;

            const object = member.object() orelse return null;
            current = unwrap_cast_and_grouping(object);

            continue;
        }

        if (current.kind() == .this) {
            if (count == path_segment_count_max) return null;

            reverse[count] = "this";
            count += 1;

            break;
        }

        if (current.kind() != .identifier_node) return null;

        const text = context.span_text(current.span());
        if (scan.word_in(&constant_names, text)) return null;
        if (count == path_segment_count_max) return null;

        reverse[count] = text;
        count += 1;

        break;
    } else return null;

    if (count == 0) return null;

    var result: Path = .{ .count = count, .segments = undefined };

    for (0..count) |index| {
        result.segments[index] = reverse[count - 1 - index];
    }

    return result;
}

fn asserted_path_in_span(
    context: *const Context,
    search: Span,
    owner: View,
    path: *const Path,
    window: AssertWindow,
) bool {
    assert(search.end() <= context.source.len);
    assert(path.count > 0);
    assert(window.before <= context.source.len);

    const extent = Extent.of(search).clipped(.{ .after = window.after, .before = window.before });
    var assertions = context.uses().assertions(context, path.segments[0], extent);

    for (0..assertions.remaining()) |_| {
        const index = assertions.next() orelse break;
        const token = context.tokens[index];
        if (!token.is_keyword(.assert)) continue;

        const token_owner = context.function_at(token.offset);
        if (!same_function(&.{ .left = owner, .right = token_owner })) continue;

        const range = support.assert_arguments(context, index) orelse continue;
        if (mentions_path(context, context.tokens[range.start..range.end], path)) return true;
    }

    return false;
}

fn mentions_path(context: *const Context, tokens: []const Token, path: *const Path) bool {
    assert(tokens.len <= context.tokens.len);
    assert(path.count > 0);
    assert(path.count <= path_segment_count_max);

    const wants_this = std.mem.eql(u8, path.segments[0], "this");

    for (tokens, 0..) |token, index| {
        const matches_head = if (wants_this)
            token.exact_kind(JsKind) == .this_keyword
        else
            token.kind == .identifier and std.mem.eql(u8, context.text(token), path.segments[0]);

        if (!matches_head) continue;

        if (significant_previous(tokens, index)) |before| {
            if (tokens[before].is_punctuation(.dot)) continue;
        }

        const end = match_path_tail(context, tokens, index, path) orelse continue;

        if (next_significant(tokens, end + 1)) |after| {
            if (tokens[after].is_punctuation(.paren_open)) continue;
            if (tokens[after].is_punctuation(.assign)) continue;
        }

        return true;
    }

    return false;
}

fn match_path_tail(
    context: *const Context,
    tokens: []const Token,
    first: usize,
    path: *const Path,
) ?usize {
    assert(first < tokens.len);
    assert(path.count > 0);

    var cursor = first;

    for (1..path.count) |segment| {
        const dot = next_significant(tokens, cursor + 1) orelse return null;
        if (!tokens[dot].is_punctuation(.dot)) return null;

        const next = next_significant(tokens, dot + 1) orelse return null;
        if (tokens[next].kind != .identifier) return null;
        if (!std.mem.eql(u8, context.text(tokens[next]), path.segments[segment])) return null;

        cursor = next;
    }

    assert(cursor >= first);

    return cursor;
}

fn bounded_by_loop(context: *const Context, site: View, name: []const u8) bool {
    assert(site.span().end() <= context.source.len);
    assert(name.len > 0);

    var ancestors = site.ancestors();

    for (0..ancestors.remaining) |_| {
        const held = ancestors.next() orelse break;

        switch (held.category()) {
            .function, .lambda => return false,
            .loop => {},
            else => continue,
        }

        const body = held.child_first_of(.block) orelse held.children().last() orelse continue;
        const start = held.span().offset;
        const end = body.span().offset;

        assert(start <= end);

        if (scan.find_word(&.{ .haystack = context.source[start..end], .name = name })) return true;
    }

    return false;
}

fn asserted_before_statement(
    context: *const Context,
    options: *const struct { expression: JsView, statement: JsView },
) bool {
    assert(options.statement.kind() == .return_statement);
    assert(options.statement.span().end() <= context.source.len);
    assert(options.expression.span().end() <= context.source.len);

    var current = options.statement;

    for (0..unwrap_depth_max) |_| {
        const parent = current.parent() orelse return false;
        if (parent.kind() != .labeled_statement) break;

        current = parent;
    }

    const parent = current.parent() orelse return false;

    switch (parent.kind()) {
        .statement_block, .switch_case, .switch_default => {},
        else => return false,
    }

    const previous = sibling_previous(current) orelse return false;
    if (previous.kind() != .expression_statement) return false;

    const call = previous.child_first() orelse return false;

    return assertion_call_checks_expression(context, &.{
        .expression = options.expression,
        .raw_call = call,
    });
}

fn sibling_previous(target: JsView) ?JsView {
    assert(target.index() < target.node_count());

    const view: View = .{ .javascript = target };
    const held = view.sibling_previous() orelse return null;

    assert(held.index() < target.index());

    return held.javascript;
}

fn asserted_before_sequence_tail(
    context: *const Context,
    options: *const struct { expression: JsView, raw_value: JsView },
) bool {
    assert(options.raw_value.span().end() <= context.source.len);
    assert(options.expression.span().end() <= context.source.len);

    const inner = unwrap_parens_only(options.raw_value);
    if (inner.kind() != .sequence_expression) return false;

    var items = inner.children();
    var penultimate: ?JsView = null;
    var last: ?JsView = null;

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;

        penultimate = last;
        last = item;
    }

    const before = penultimate orelse return false;

    return assertion_call_checks_expression(context, &.{
        .expression = options.expression,
        .raw_call = before,
    });
}

fn assertion_call_checks_expression(
    context: *const Context,
    options: *const struct { expression: JsView, raw_call: JsView },
) bool {
    assert(options.raw_call.span().end() <= context.source.len);
    assert(options.expression.span().end() <= context.source.len);

    const head_index = assertion_call_head_index(context, options.raw_call) orelse return false;
    const range = support.assert_arguments(context, head_index) orelse return false;

    return assertion_mentions_expression_name(
        context,
        context.tokens[range.start..range.end],
        options.expression,
    );
}

fn assertion_call_head_index(context: *const Context, raw: JsView) ?u32 {
    assert(raw.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const expression = unwrap_parens_only(raw);
    if (expression.kind() != .call_expression) return null;

    var head = expression.child_first() orelse return null;

    for (0..unwrap_depth_max) |_| {
        switch (head.kind()) {
            .call_expression,
            .member_expression,
            .non_null_expression,
            .parenthesized_expression,
            => head = head.child_first() orelse return null,
            else => break,
        }
    }

    if (head.kind() != .identifier_node) return null;

    const index = context.lexer_index_at(head.span().offset) orelse return null;
    if (!context.tokens[index].is_keyword(.assert)) return null;
    return index;
}

fn assertion_mentions_expression_name(
    context: *const Context,
    assert_tokens: []const Token,
    root: JsView,
) bool {
    assert(assert_tokens.len <= context.tokens.len);
    assert(root.span().end() <= context.source.len);

    var stack: [eval_stack_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..eval_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        if (expression_name_mentioned_step(context, assert_tokens, stack[count], &stack, &count)) {
            return true;
        }
    }

    return false;
}

fn expression_name_mentioned_step(
    context: *const Context,
    assert_tokens: []const Token,
    node: JsView,
    stack: *[eval_stack_max]JsView,
    count: *u32,
) bool {
    assert(assert_tokens.len <= context.tokens.len);
    assert(node.index() < node.node_count());
    assert(count.* <= eval_stack_max);

    switch (node.kind()) {
        .identifier_node => {
            const name = context.span_text(node.span());
            if (scan.word_in(&constant_names, name)) return false;

            const path = single_path(name);

            return mentions_path(context, assert_tokens, &path);
        },
        .member_expression => {
            if (parse_path(context, node)) |path| {
                if (mentions_path(context, assert_tokens, &path)) return true;
                if (path.count > 1) {
                    return mentions_bare_identifier(context, assert_tokens, path.segments[0]);
                }

                return false;
            }

            if (node.child_first()) |object| push_view(stack, count, object);

            return false;
        },
        .call_expression => {
            push_call_read_views(node, stack, count);

            return false;
        },
        else => {
            push_expression_read_children(node, stack, count);

            return false;
        },
    }
}

fn push_call_read_views(node: JsView, stack: *[eval_stack_max]JsView, count: *u32) void {
    assert(node.kind() == .call_expression);
    assert(count.* <= eval_stack_max);

    if (node.child_first()) |callee| {
        if (callee.kind() == .member_expression) {
            if (callee.as_member()) |member| {
                if (member.object()) |object| push_view(stack, count, object);
            }
        }
    }

    if (node.child_first_of(.arguments)) |arguments| {
        var items = arguments.children();

        for (0..items.remaining) |_| {
            if (items.next()) |argument| push_view(stack, count, argument);
        }
    }
}

fn push_expression_read_children(node: JsView, stack: *[eval_stack_max]JsView, count: *u32) void {
    assert(node.index() < node.node_count());
    assert(count.* <= eval_stack_max);

    switch (node.kind()) {
        .as_expression,
        .await_expression,
        .non_null_expression,
        .parenthesized_expression,
        .satisfies_expression,
        .spread_element,
        .template_substitution,
        .unary_expression,
        .update_expression,
        .yield_expression,
        => {
            if (node.child_first()) |child| push_view(stack, count, child);
        },
        .type_assertion => {
            if (type_assertion_operand(node)) |operand| push_view(stack, count, operand);
        },
        .sequence_expression => {
            if (node.children().last()) |last| push_view(stack, count, last);
        },
        .assignment_expression,
        .augmented_assignment_expression,
        .binary_expression,
        .subscript_expression,
        => {
            if (node.child_at(0)) |lhs| push_view(stack, count, lhs);
            if (node.child_at(1)) |rhs| push_view(stack, count, rhs);
        },
        .ternary_expression => {
            if (node.child_at(1)) |consequent| push_view(stack, count, consequent);
            if (node.child_at(2)) |alternate| push_view(stack, count, alternate);
        },
        .template_string => push_template_hole_views(node, stack, count),
        else => {},
    }
}

fn mentions_bare_identifier(
    context: *const Context,
    tokens: []const Token,
    name: []const u8,
) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    const wants_this = std.mem.eql(u8, name, "this");

    for (tokens, 0..) |token, index| {
        const matched = if (wants_this)
            token.exact_kind(JsKind) == .this_keyword
        else
            token.kind == .identifier and std.mem.eql(u8, context.text(token), name);

        if (!matched) continue;

        if (significant_previous(tokens, index)) |before| {
            if (tokens[before].is_punctuation(.dot)) continue;
        }

        if (next_significant(tokens, index + 1)) |after| {
            if (tokens[after].is_punctuation(.dot)) continue;
            if (tokens[after].is_punctuation(.paren_open)) continue;
            if (tokens[after].is_punctuation(.assign)) continue;
        }

        return true;
    }

    return false;
}

fn bound_to_computation(context: *const Context, scope: BoundScope, expression: JsView) ?u32 {
    assert(scope.block.span().end() <= context.source.len);
    assert(expression.span().end() <= context.source.len);

    if (expression.kind() != .identifier_node) return null;

    const name = context.span_text(expression.span());
    if (scan.word_in(&constant_names, name)) return null;

    const outer = scope.block.span();
    const target = expression.span();
    const extent = Extent.of(outer).clipped(.{ .before = target.offset });
    var writes = context.uses().writes(context, name, extent);
    var cleared_offset: ?u32 = null;
    var computed_offset: ?u32 = null;

    for (0..writes.remaining()) |_| {
        const node = context.view(writes.next_last() orelse break);
        const decided_offset = @max(cleared_offset orelse 0, computed_offset orelse 0);
        if (node.span().offset < decided_offset) break;
        if (node != .javascript) continue;
        if (!covers(.{ .inner = node.span(), .outer = outer })) continue;

        const node_owner = context.function_at(node.span().offset);
        if (!same_function(&.{ .left = scope.owner, .right = node_owner })) continue;

        const write = write_or_step(context, node.javascript, name) orelse continue;

        if (!write_reaches_site(
            context,
            .{ .block = scope.block, .node = node.javascript, .owner = scope.owner },
            target,
            &.{ .declares = write.declares, .name = name },
        )) continue;

        if (write.computed) {
            computed_offset = @max(computed_offset orelse 0, write.offset);
        } else if (write.conditional) {} else {
            if (executes_before_site(
                .{ .block = scope.block, .node = node.javascript },
                target,
            )) {
                cleared_offset = @max(cleared_offset orelse 0, write.offset);
            }
        }
    }

    const computed = computed_offset orelse return null;

    if (cleared_offset) |cleared| {
        if (computed <= cleared) return null;
    }

    return computed;
}

fn write_or_step(context: *const Context, node: JsView, name: []const u8) ?Write {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    if (node.kind() != .update_expression) return write_to_name(context, node, name);

    const operand = unwrap_grouping(node.child_first() orelse return null);
    if (operand.kind() != .identifier_node) return null;
    if (!std.mem.eql(u8, context.span_text(operand.span()), name)) return null;

    return .{
        .computed = true,
        .conditional = false,
        .declares = false,
        .offset = node.span().offset,
    };
}

fn write_to_name(context: *const Context, node: JsView, name: []const u8) ?Write {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    return switch (node.kind()) {
        .variable_declarator => declarator_write(context, node, name),
        .assignment_expression => assign_write(context, node, name),
        .augmented_assignment_expression => augmented_write(context, node, name),
        else => null,
    };
}

fn declarator_write(context: *const Context, node: JsView, name: []const u8) ?Write {
    assert(node.kind() == .variable_declarator);
    assert(name.len > 0);

    const declarator = node.as_declarator() orelse return null;
    const target = declarator.target() orelse return null;
    const value = declarator.value() orelse return null;
    const matched = match_pattern(context, target, name) orelse return null;
    const computed = resolve_pattern_computed(context, value, &matched);

    return .{
        .computed = computed,
        .conditional = false,
        .declares = true,
        .offset = node.span().offset,
    };
}

fn declared_value(context: *const Context, node: JsView, name: []const u8) ?JsView {
    assert(node.kind() == .variable_declarator);
    assert(name.len > 0);

    const declarator = node.as_declarator() orelse return null;
    const target = declarator.target() orelse return null;
    const value = declarator.value() orelse return null;
    const matched = match_pattern(context, target, name) orelse return null;
    if (matched.default_computed) return null;
    return pattern_value(context, value, &matched);
}

fn assign_write(context: *const Context, node: JsView, name: []const u8) ?Write {
    assert(node.kind() == .assignment_expression);
    assert(name.len > 0);

    const lhs = node.child_at(0) orelse return null;
    const rhs = node.child_at(1) orelse return null;
    const matched = match_pattern(context, lhs, name) orelse return null;
    const computed = resolve_pattern_computed(context, rhs, &matched);

    return .{
        .computed = computed,
        .conditional = false,
        .declares = false,
        .offset = node.span().offset,
    };
}

fn augmented_write(context: *const Context, node: JsView, name: []const u8) ?Write {
    assert(node.kind() == .augmented_assignment_expression);
    assert(name.len > 0);

    const raw_lhs = node.child_at(0) orelse return null;
    const rhs = node.child_at(1) orelse return null;
    const lhs = unwrap_grouping(raw_lhs);
    if (lhs.kind() != .identifier_node) return null;
    if (!std.mem.eql(u8, context.span_text(lhs.span()), name)) return null;

    return switch (augmented_operator(node)) {
        .arithmetic => .{
            .computed = !appends_a_string(context, node),
            .conditional = false,
            .declares = false,
            .offset = node.span().offset,
        },
        .logical => .{
            .computed = is_computed(context, rhs, false),
            .conditional = true,
            .declares = false,
            .offset = node.span().offset,
        },
        .other => null,
    };
}

fn match_pattern(context: *const Context, root: JsView, name: []const u8) ?PatternMatch {
    assert(root.span().end() <= context.source.len);
    assert(name.len > 0);

    var queue: [pattern_work_max]PatternWork = undefined;
    var count: u32 = 1;

    queue[0] = .{
        .default_computed = false,
        .node = unwrap_grouping(root),
        .parent = null,
        .step = null,
    };

    for (0..pattern_work_max) |cursor| {
        if (cursor >= count) return null;

        const entry = queue[cursor];
        const node = entry.node;

        const is_leaf = node.kind() == .identifier_node or
            node.kind() == .shorthand_property_identifier_pattern;

        if (is_leaf) {
            if (std.mem.eql(u8, context.span_text(node.span()), name)) {
                return build_pattern_match(&queue, @intCast(cursor));
            }

            continue;
        }

        expand_pattern(context, &queue, &count, @intCast(cursor));
    }

    return null;
}

fn expand_pattern(
    context: *const Context,
    queue: *[pattern_work_max]PatternWork,
    count: *u32,
    parent_index: u8,
) void {
    assert(parent_index < count.*);
    assert(count.* <= pattern_work_max);

    const entry = queue[parent_index];
    const node = entry.node;

    switch (node.kind()) {
        .array_pattern, .array => expand_array_pattern(queue, count, parent_index, &entry),
        .object_pattern, .object => {
            expand_object_pattern(context, queue, count, parent_index, &entry);
        },
        .assignment_pattern => {
            const target = node.child_at(0) orelse return;
            const default_expression = node.child_at(1);
            const default_computed = entry.default_computed or
                (if (default_expression) |held| is_computed(context, held, false) else false);

            push_pattern(queue, count, &.{
                .default_computed = default_computed,
                .node = unwrap_grouping(target),
                .parent = parent_index,
                .step = null,
            });
        },
        .object_assignment_pattern => {
            const target = node.child_at(0) orelse return;
            const default_expression = node.child_at(1);
            const default_computed = entry.default_computed or
                (if (default_expression) |held| is_computed(context, held, false) else false);

            push_pattern(queue, count, &.{
                .default_computed = default_computed,
                .node = unwrap_grouping(target),
                .parent = parent_index,
                .step = null,
            });
        },
        else => {},
    }
}

fn expand_array_pattern(
    queue: *[pattern_work_max]PatternWork,
    count: *u32,
    parent_index: u8,
    entry: *const PatternWork,
) void {
    assert(parent_index < count.*);
    assert(entry.node.kind() == .array_pattern or entry.node.kind() == .array);
    assert(count.* <= pattern_work_max);

    var children = entry.node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .rest_pattern) break;
        if (child.kind() == .spread_element) break;

        const ordinal = array_child_ordinal(&.{ .parent = entry.node, .target = child });

        push_pattern(queue, count, &.{
            .default_computed = entry.default_computed,
            .node = unwrap_grouping(child),
            .parent = parent_index,
            .step = .{ .array_slot = ordinal },
        });
    }
}

fn expand_object_pattern(
    context: *const Context,
    queue: *[pattern_work_max]PatternWork,
    count: *u32,
    parent_index: u8,
    entry: *const PatternWork,
) void {
    assert(parent_index < count.*);
    assert(entry.node.kind() == .object_pattern or entry.node.kind() == .object);
    assert(count.* <= pattern_work_max);

    var children = entry.node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .shorthand_property_identifier_pattern => {
                const key = context.span_text(child.span());

                push_pattern(queue, count, &.{
                    .default_computed = entry.default_computed,
                    .node = child,
                    .parent = parent_index,
                    .step = .{ .object_key = key },
                });
            },
            .object_assignment_pattern => {
                const key_node = child.child_at(0) orelse continue;
                const key = context.span_text(key_node.span());

                push_pattern(queue, count, &.{
                    .default_computed = entry.default_computed,
                    .node = child,
                    .parent = parent_index,
                    .step = .{ .object_key = key },
                });
            },
            .pair_pattern, .pair => {
                const key_node = child.child_at(0) orelse continue;
                const value_node = child.child_at(1) orelse continue;
                const key = property_key_name(context, key_node) orelse continue;

                push_pattern(queue, count, &.{
                    .default_computed = entry.default_computed,
                    .node = unwrap_grouping(value_node),
                    .parent = parent_index,
                    .step = .{ .object_key = key },
                });
            },
            else => {},
        }
    }
}

fn push_pattern(queue: *[pattern_work_max]PatternWork, count: *u32, work: *const PatternWork) void {
    assert(count.* <= pattern_work_max);
    assert(work.node.index() < work.node.node_count());

    if (count.* == pattern_work_max) return;

    queue[count.*] = work.*;
    count.* += 1;
}

fn build_pattern_match(queue: *const [pattern_work_max]PatternWork, leaf: u8) ?PatternMatch {
    assert(leaf < pattern_work_max);

    var reverse: [pattern_depth_max]PatternStep = undefined;
    var depth: u32 = 0;
    var current: ?u8 = leaf;
    const default_computed = queue[leaf].default_computed;

    for (0..pattern_work_max) |_| {
        const index = current orelse break;
        const entry = queue[index];

        if (entry.step) |step| {
            if (depth == pattern_depth_max) return null;

            reverse[depth] = step;
            depth += 1;
        }

        current = entry.parent;
    }

    var match: PatternMatch = .{
        .default_computed = default_computed,
        .depth = depth,
        .steps = undefined,
    };

    for (0..depth) |index| {
        match.steps[index] = reverse[depth - 1 - index];
    }

    assert(match.depth <= pattern_depth_max);

    return match;
}

fn resolve_pattern_computed(
    context: *const Context,
    raw_rhs: JsView,
    match: *const PatternMatch,
) bool {
    assert(raw_rhs.span().end() <= context.source.len);
    assert(match.depth <= pattern_depth_max);

    const value = pattern_value(context, raw_rhs, match) orelse return match.default_computed;
    if (match.default_computed) return true;
    return is_computed(context, value, false);
}

fn pattern_value(context: *const Context, raw_rhs: JsView, match: *const PatternMatch) ?JsView {
    assert(raw_rhs.span().end() <= context.source.len);
    assert(match.depth <= pattern_depth_max);

    var current = unwrap_value_expression(raw_rhs);

    for (match.steps[0..match.depth]) |step| {
        const literal = unwrap_slots(current);

        const next = switch (step) {
            .array_slot => |ordinal| array_rhs_slot(literal, ordinal),
            .object_key => |key| object_rhs_key(context, literal, key),
        };

        current = unwrap_value_expression(next orelse return null);
    }

    return current;
}

fn array_child_ordinal(options: *const struct { parent: JsView, target: JsView }) u32 {
    assert(options.parent.index() < options.target.index());
    assert(options.target.token_start() <= options.parent.token_end());

    var positions = options.parent.positions();
    var commas: u32 = 0;

    for (0..options.parent.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        if (position >= options.target.token_start()) break;
        if (options.parent.token_kind(position) == .comma) commas += 1;
    }

    assert(commas <= options.parent.raw.len);

    return commas;
}

fn array_rhs_slot(rhs: JsView, target: u32) ?JsView {
    assert(rhs.index() < rhs.node_count());

    if (rhs.kind() != .array) return null;

    var children = rhs.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .spread_element) return null;

        const ordinal = array_child_ordinal(&.{ .parent = rhs, .target = child });
        if (ordinal == target) return child;
        if (ordinal > target) return null;
    }

    return null;
}

fn object_rhs_key(context: *const Context, rhs: JsView, target: []const u8) ?JsView {
    assert(rhs.span().end() <= context.source.len);
    assert(target.len > 0);

    if (rhs.kind() != .object) return null;

    var children = rhs.children();
    var found: ?JsView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .pair => {
                const key_node = child.child_at(0) orelse continue;
                const value_node = child.child_at(1) orelse continue;
                const key = property_key_name(context, key_node) orelse continue;
                if (std.mem.eql(u8, key, target)) found = value_node;
            },
            .shorthand_property_identifier => {
                if (std.mem.eql(u8, context.span_text(child.span()), target)) found = child;
            },
            .method_definition => {
                const key_node = child.child_first() orelse continue;
                const key = property_key_name(context, key_node) orelse continue;
                if (std.mem.eql(u8, key, target)) found = child;
            },
            else => {},
        }
    }

    return found;
}

fn property_key_name(context: *const Context, key: JsView) ?[]const u8 {
    assert(key.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    switch (key.kind()) {
        .identifier_node, .property_identifier, .number_node => {
            return context.span_text(key.span());
        },
        .string_node => {
            const text = context.span_text(key.span());
            if (text.len < 2) return null;
            return text[1 .. text.len - 1];
        },
        else => return null,
    }
}

fn write_reaches_site(
    context: *const Context,
    nodes: struct { block: JsView, node: JsView, owner: View },
    target: Span,
    write: *const struct { declares: bool, name: []const u8 },
) bool {
    assert(nodes.block.span().end() <= context.source.len);
    assert(write.name.len > 0);

    if (write.declares) {
        if (is_variable_declarator(nodes.node)) return true;

        const scope = enclosing_lexical_scope(&.{ .block = nodes.block, .node = nodes.node });

        return covers(.{ .inner = target, .outer = scope.span() });
    }

    return !shadowed_at(
        context,
        .{ .block = nodes.block, .node = nodes.node, .owner = nodes.owner, .target = target },
        write.name,
    );
}

fn is_variable_declarator(node: JsView) bool {
    assert(node.index() < node.node_count());

    if (node.kind() == .variable_declaration) return true;
    if (node.kind() != .variable_declarator) return false;

    const parent = node.parent() orelse return false;

    assert(parent.index() < node.index());

    return parent.kind() == .variable_declaration;
}

fn enclosing_lexical_scope(options: *const struct { block: JsView, node: JsView }) JsView {
    assert(options.node.index() > options.block.index());
    assert(options.block.index() < options.block.node_count());

    var current = options.node;

    for (0..options.node.index()) |_| {
        const parent = current.parent() orelse return options.block;
        if (parent.index() == options.block.index()) return options.block;
        if (opens_a_lexical_scope(parent)) return parent;

        current = parent;
    }

    return options.block;
}

fn opens_a_lexical_scope(node: JsView) bool {
    assert(node.index() < node.node_count());

    return switch (node.kind()) {
        .catch_clause,
        .do_statement,
        .else_clause,
        .for_in_statement,
        .for_statement,
        .if_statement,
        .statement_block,
        .switch_statement,
        .while_statement,
        => true,
        else => false,
    };
}

fn scope_outside_target(
    context: *const Context,
    options: *const struct { block: JsView, node: JsView },
    target: Span,
) ?JsView {
    assert(options.block.index() < options.block.node_count());
    assert(options.node.index() < options.node.node_count());

    var current = options.node;
    var found: ?JsView = null;

    for (0..options.node.index()) |_| {
        var parent = current.parent() orelse break;
        if (parent.index() <= options.block.index()) break;
        if (covers(.{ .inner = target, .outer = parent.span() })) break;

        if (parent.kind() == .if_statement) {
            const first = context.branch_first(.{ .javascript = parent });
            if (!covers(.{ .inner = target, .outer = first.span() })) parent = first.javascript;
        }

        if (opens_a_lexical_scope(parent)) found = parent;

        current = parent;
    }

    return found;
}

fn shadowed_at(
    context: *const Context,
    scope: struct { block: JsView, node: JsView, owner: View, target: Span },
    name: []const u8,
) bool {
    assert(scope.block.span().end() <= context.source.len);
    assert(scope.node.span().end() <= context.source.len);
    assert(name.len > 0);

    const offset = scope.node.span().offset;

    const outer = scope_outside_target(
        context,
        &.{ .block = scope.block, .node = scope.node },
        scope.target,
    ) orelse return false;

    const extent = Extent.of(outer.span()).clipped(.{ .before = offset });
    var declarations = context.uses().declarations(context, name, extent);

    for (0..declarations.remaining()) |_| {
        const held = context.view(declarations.next_last() orelse break);
        if (held != .javascript) continue;
        if (held.javascript.kind() != .variable_declarator) continue;
        if (is_variable_declarator(held.javascript)) continue;

        const held_owner = context.function_at(held.span().offset);
        if (!same_function(&.{ .left = scope.owner, .right = held_owner })) continue;

        const declarator = held.javascript.as_declarator() orelse continue;
        const target = declarator.target() orelse continue;
        if (!pattern_binds_name(context, target, name)) continue;

        const lexical_scope = enclosing_lexical_scope(&.{
            .block = scope.block,
            .node = held.javascript,
        });

        if (!lexical_scope.span().contains(offset)) continue;
        if (!covers(.{ .inner = scope.target, .outer = lexical_scope.span() })) return true;
    }

    return false;
}

fn pattern_binds_name(context: *const Context, root: JsView, name: []const u8) bool {
    assert(root.span().end() <= context.source.len);
    assert(name.len > 0);

    var stack: [pattern_work_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = unwrap_grouping(root);

    for (0..pattern_work_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const node = stack[count];

        switch (node.kind()) {
            .identifier_node, .shorthand_property_identifier_pattern => {
                if (std.mem.eql(u8, context.span_text(node.span()), name)) return true;
            },
            .array_pattern, .object_pattern, .rest_pattern => {
                var children = node.children();

                for (0..children.remaining) |_| {
                    const child = children.next() orelse break;
                    if (count == pattern_work_max) break;

                    stack[count] = unwrap_grouping(child);
                    count += 1;
                }
            },
            .assignment_pattern, .object_assignment_pattern => {
                if (node.child_at(0)) |target| {
                    if (count < pattern_work_max) {
                        stack[count] = unwrap_grouping(target);
                        count += 1;
                    }
                }
            },
            .pair_pattern => {
                if (node.child_at(1)) |value| {
                    if (count < pattern_work_max) {
                        stack[count] = unwrap_grouping(value);
                        count += 1;
                    }
                }
            },
            else => {},
        }
    }

    return false;
}

fn executes_before_site(
    options: struct { block: JsView, node: JsView },
    target: Span,
) bool {
    assert(options.node.index() >= options.block.index());
    assert(options.block.index() < options.block.node_count());

    const block = options.block;
    const node = options.node;
    if (node.index() == block.index()) return true;

    var child = node;

    for (0..node.index()) |_| {
        const parent = child.parent() orelse return true;
        if (parent.index() == block.index()) return true;

        if (makes_child_conditional(&.{ .child = child, .parent = parent }, target)) return false;

        child = parent;
    }

    return true;
}

fn makes_child_conditional(
    options: *const struct { child: JsView, parent: JsView },
    target: Span,
) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.child.index() < options.child.node_count());

    switch (options.parent.kind()) {
        .catch_clause,
        .do_statement,
        .else_clause,
        .for_in_statement,
        .for_statement,
        .if_statement,
        .switch_case,
        .switch_default,
        .switch_statement,
        .try_statement,
        .while_statement,
        => return !covers(.{ .inner = target, .outer = options.parent.span() }),
        .ternary_expression => {
            const cond = options.parent.child_at(0) orelse return true;
            if (options.child.index() == cond.index()) return false;
            return !covers(.{ .inner = target, .outer = options.child.span() });
        },
        .binary_expression => {
            if (binary_operator(options.parent) != .logical) return false;

            const rhs = options.parent.child_at(1) orelse return false;
            if (options.child.index() != rhs.index()) return false;
            return !covers(.{ .inner = target, .outer = rhs.span() });
        },
        .augmented_assignment_expression => {
            if (augmented_operator(options.parent) != .logical) return false;

            const rhs = options.parent.child_at(1) orelse return false;
            if (options.child.index() != rhs.index()) return false;
            return !covers(.{ .inner = target, .outer = rhs.span() });
        },
        .assignment_pattern, .object_assignment_pattern => {
            const default_expression = options.parent.child_at(1) orelse return false;
            if (options.child.index() != default_expression.index()) return false;
            return !covers(.{ .inner = target, .outer = default_expression.span() });
        },
        .call_expression, .member_expression, .subscript_expression => {
            const chain = options.parent.child_first_of(.optional_chain) orelse return false;
            if (options.child.span().offset <= chain.span().offset) return false;
            return !covers(.{ .inner = target, .outer = options.child.span() });
        },
        .statement_block => {
            const above = options.parent.parent() orelse return false;

            switch (above.kind()) {
                .finally_clause, .statement_block => return false,
                else => {},
            }

            return !covers(.{ .inner = target, .outer = options.parent.span() });
        },
        else => return false,
    }
}

fn names_error(context: *const Context, expression: JsView) bool {
    assert(expression.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (expression.kind() != .identifier_node) return false;

    const text = context.span_text(expression.span());
    if (std.mem.eql(u8, text, "error")) return true;
    return std.mem.eql(u8, text, "err");
}

fn can_carry_error(context: *const Context, spelled: []const u8) bool {
    assert(spelled.len <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (spelled.len == 0) return true;
    if (context.front.language == .javascript) return true;
    return scan.find(&.{ .haystack = spelled, .needle = "Error" }) != null or
        scan.find(&.{ .haystack = spelled, .needle = "Exception" }) != null;
}

fn report_value(sink: *Sink, span: Span, name: []const u8) void {
    assert(span.length > 0);
    assert(name.len <= std.math.maxInt(u32));

    const named = scan.utf8_or(&.{ .bytes = name, .fallback = "the name" });

    assert(named.len <= @max(name.len, "the name".len));

    if (named.len == 0) {
        sink.report(span, "the function returns an unasserted value");

        return;
    }

    sink.report_formatted(span, "the function {s} returns an unasserted value", .{named});
}

fn covers(options: struct { inner: Span, outer: Span }) bool {
    if (options.inner.offset < options.outer.offset) return false;
    if (options.inner.end() > options.outer.end()) return false;

    assert(options.inner.length <= options.outer.length);

    return true;
}

fn same_function(options: *const struct { left: ?View, right: ?View }) bool {
    const first = options.left orelse return options.right == null;
    const second = options.right orelse return false;

    assert(first.index() < first.node_count());
    assert(second.index() < second.node_count());

    return first.index() == second.index();
}

fn significant_previous(tokens: []const Token, index: usize) ?usize {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < index);

            return cursor;
        }
    }

    return null;
}

fn next_significant(tokens: []const Token, start: usize) ?usize {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[start..], start..) |token, position| {
        if (Token.is_significant(token.kind)) return position;
    }

    return null;
}

fn expect_count(language: Language, source: []const u8, count: u32) !void {
    assert(language == .javascript or language == .typescript);
    assert(source.len > 0);

    var findings = try testing.analyze(assert_return_value, language, source);
    defer findings.deinit();

    if (findings.count() != count) findings.print();

    try std.testing.expectEqual(count, findings.count());
}

fn expect_tsx_count(source: []const u8, count: u32) !void {
    assert(source.len > 0);
    assert(source.len <= std.math.maxInt(u32));

    var findings = try testing.analyze_tsx(assert_return_value, source);
    defer findings.deinit();

    if (findings.count() != count) findings.print();

    try std.testing.expectEqual(count, findings.count());
}

test "tsx jsx attributes named as or satisfies are not casts" {
    const as_attribute =
        "function Users() {\n    return (\n        <main>\n" ++
        "            <Heading as=\"h1\" className=\"title\">\n" ++
        "            </Heading>\n        </main>\n    );\n}\n";

    const satisfies_attribute =
        "function Users() {\n    return <Heading satisfies=\"h1\" />;\n}\n";

    const real_cast = "function read(value: unknown) {\n    return value as number;\n}\n";

    try expect_tsx_count(as_attribute, 0);
    try expect_count(.javascript, as_attribute, 0);
    try expect_tsx_count(satisfies_attribute, 0);
    try expect_tsx_count(real_cast, 1);
}

test "javascript string concatenation and template literals are quiet" {
    const quiet_js = [_][]const u8{
        "function f(v) { return 'FUNCTION(' + v + ')'; }\n",
        "function greet() { return 'Hi ' + this.name; }\n",
        "function f(x) { return `${x * 2}`; }\n",
        "function f(u, s) { return u + `/path/${s}`; }\n",
        "function f(z, h) { return (z >= 0 ? '+' : '') + h; }\n",
        "function f(x) { return 'n=' + (x * 2); }\n",
        "function f(x) { return (x * 2) + 'px'; }\n",
    };

    for (quiet_js) |source| {
        try expect_count(.javascript, source, 0);
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.javascript, "function f(a, b) { return a + b; }\n", 1);
    try expect_count(.javascript, "function f(c, x) { return c ? 'a' + x : x * 2; }\n", 1);
    try expect_count(
        .typescript,
        "function read(value: number): number { return Number(`${value as number}`); }\n",
        1,
    );
}

test "arithmetic inside a returned comparison decides the comparison" {
    const quiet_sources = [_][]const u8{
        "function f(x) { return x + 1 === 0; }\n",
        "function f(a, b, c) { return a - b - c > 1; }\n",
        "function f() { return (this.getUint8() & 1) === 1; }\n",
        "function f(i, d) { return (i + 1) % 2 === d % 2; }\n",
        "function f(a, b, e) { return Math.abs(a - b) < e; }\n",
        "function f(y) { return (y % 4 === 0 && y % 100 !== 0) || y % 400 === 0; }\n",
        "function f(x) { return !(x & 1); }\n",
        "function f(x) { return !(x + 1); }\n",
        "function f(x) { return !!(x & 16); }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.javascript, source, 0);
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.javascript, "function f(x) { return x + 1; }\n", 1);
    try expect_count(.javascript, "function f() { return this.getUint8() & 1; }\n", 1);
    try expect_count(.javascript, "function f(x) { return (x + 1 === 0) + 1; }\n", 1);
}

test "infinity and nan are constants in javascript and typescript" {
    const quiet_sources = [_][]const u8{
        "function f() { return -Infinity; }\n",
        "function f() { return - Infinity; }\n",
        "function f() { return Infinity; }\n",
        "function f() { return NaN; }\n",
        "function f() { return -NaN; }\n",
        "function f(c) { return c.negative ? -Infinity : Infinity; }\n",
        "function f(a, s) { return a ? NaN : (s ? - Infinity : Infinity); }\n",
        "function f() { let max = -Infinity; return max; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.javascript, source, 0);
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.javascript, "function f(x) { return x + Infinity; }\n", 1);
    try expect_count(.javascript, "function f(x) { return -x; }\n", 1);
}

test "arithmetic and casts inside returned jsx are quiet" {
    const style =
        "function Tree(depth: number) {\n" ++
        "    return <div style={{ paddingLeft: depth * 22 + 4 }}></div>;\n}\n";

    const child = "function Count(count: number) {\n    return <span>{count + 1}</span>;\n}\n";

    const click =
        "function Button() {\n" ++
        "    return <div onClick={1 as unknown as () => void}></div>;\n}\n";

    const branch =
        "function View(ok: boolean, count: number) {\n" ++
        "    return ok ? <span>{count + 1}</span> : null;\n}\n";

    try expect_tsx_count(style, 0);
    try expect_tsx_count(child, 0);
    try expect_tsx_count(click, 0);
    try expect_tsx_count(branch, 0);
    try expect_count(.javascript, "function Count(n) { return <span>{n + 1}</span>; }\n", 0);
}

test "a composite literal stays a literal under a direct cast or operator" {
    const quiet_ts = [_][]const u8{
        "function a(x: number) { return [x, 1] as const; }\n",
        "function b(x: number) { return { x } as T; }\n",
        "function c(x: number, k: boolean) { return k ? [x, 1] as const : null; }\n",
        "function d(x: number, k: boolean) { return k ? { x } as T : null; }\n",
        "function e(x: number) { return [x] + 1; }\n",
        "function f(x: number) { return { x } + 1; }\n",
        "function g(x: number) { return [x][0] * 2; }\n",
        "function h() { return +new Date(); }\n",
        "function i() { return +(new Date); }\n",
        "function j(n: number) { return ++n == 5 ? Infinity : +new Date; }\n",
    };

    for (quiet_ts) |source| {
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.typescript, "const first = (v: number) => ({ a: v }).a * 2;\n", 1);
    try expect_count(.javascript, "function f(s) { return new Date().getTime() - s; }\n", 1);
    try expect_count(.javascript, "function f(x, y) { return [x] + y; }\n", 1);
}

test "parenthesized conditions and ternaries judge only the returned arms" {
    const quiet_sources = [_][]const u8{
        "function a(flags, x, y) { return ((flags & 4) !== 0) ? x : y; }\n",
        "function b(flags, x, y) { return (flags & 4) !== 0 ? x : y; }\n",
        "function c(n, x, y) { return (n + 1) ? x : y; }\n",
        "function d(n, x, y) { return n + 1 ? x : y; }\n",
        "function g(x) { return (x + 1) % 2 === 0; }\n",
        "function h(x) { return x + 1 === 0; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.javascript, source, 0);
    }

    try expect_count(.javascript, "function e(l) { return (l ? l + 1 : 1); }\n", 1);
    try expect_count(.javascript, "function f(l) { return l ? l + 1 : 1; }\n", 1);
}

test "template substitutions stay isolated from surrounding expressions" {
    const quiet_sources = [_][]const u8{
        "function a(f, x) { return `${f > 0}${x * 100}`; }\n",
        "function b(f, x) { return `${f}${x * 100}`; }\n",
        "function c(f, x) { return x * 2 + `${f ? 'a' : 'b'}`; }\n",
        "function d(f, x) { return x * 2 + `${f}`; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.javascript, source, 0);
    }

    try expect_count(.javascript, "function e(f, x) { return x * 2 - `${f ? 1 : 2}`; }\n", 1);
    try expect_count(.javascript, "function g(c, f, x) { return c ? `${f > 0}` : x * 2; }\n", 1);
    try expect_count(.javascript, "function h(f, x) { return Number(`${f > 0}${x * 100}`); }\n", 1);
}

test "angle brackets in generic casts are distinct from comparisons and shifts" {
    try expect_count(
        .typescript,
        "function a(x: unknown) { return x as Record<string, unknown>; }\n",
        0,
    );
    try expect_count(.typescript, "function b(x: unknown) { return x as Foo; }\n", 0);
    try expect_count(
        .typescript,
        "function e(s: any, k: string) { return (s.ws as Record<string, unknown>)?.[k]; }\n",
        0,
    );
    try expect_count(
        .typescript,
        "function n(x: unknown) { return (x as Record<string, number>).a + 1; }\n",
        1,
    );
    try expect_count(.typescript, "function f(x: number) { return x >> 1; }\n", 1);
    try expect_count(.typescript, "function g(x: number) { return x >>> 1; }\n", 1);
    try expect_count(.typescript, "function c(x: number) { return x >> 1 > 2; }\n", 0);
    try expect_count(.typescript, "function d(x: number) { return x + 1 > 2; }\n", 0);
    try expect_count(.typescript, "function h(x: number) { return x + 1 < 2 < 3; }\n", 0);
}

test "a ternary question mark is not a postfix unwrap before unary minus" {
    try expect_count(.javascript, "function a(x, y) { return x < y ? -1 : 1; }\n", 0);
    try expect_count(.javascript, "function b(x, y) { return x < y ? 1 : -1; }\n", 0);
    try expect_count(
        .typescript,
        "function c(a: string, b: string) { return a == b ? 0 : a < b ? -1 : 1; }\n",
        0,
    );
    try expect_count(.javascript, "function d(x, y) { return x < y ? -x : 1; }\n", 1);
}

test "union and intersection type arguments are not bitwise operators" {
    const quiet_sources = [_][]const u8{
        "function a(conn: any) { return conn.send<Hover | null>(1); }\n",
        "function b(conn: any) { return conn.send<Hover>(1); }\n",
        "function c(conn: any) { const h = conn.get<A & B>(); return h; }\n",
        "function d(conn: any) { const h = conn.get<A>(); return h; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.typescript, "function e(a: number, b: number) { return a | b; }\n", 1);
    try expect_count(.typescript, "function f(a: number, b: number) { return a & b; }\n", 1);
}

test "a new expression with parenthesized callee or generic braces stays a literal" {
    const quiet_sources = [_][]const u8{
        "function a(codec: any) { return new (codec as any)(); }\n",
        "function b(codec: any) { return new Codec(codec as any); }\n",
        "function c(codec: any) { return new (codec as any); }\n",
        "function d(fn: any) { return new Promise<A & { body: string }>(fn); }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.typescript, source, 0);
    }

    try expect_count(
        .typescript,
        "function e(c: any, x: number) { return new (c as any)() + x; }\n",
        1,
    );
}

test "a type in an as cast is not read as a runtime value name" {
    const quiet_sources = [_][]const u8{
        "function a() { return undefined as unknown as Response; }\n",
        "function b() { return undefined as Response; }\n",
        "function c() { return (1 as Foo) + 1; }\n",
        "function d() { return 1 + 1; }\n",
        "function e() { return 'text' as unknown as Html; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.typescript, "function f(x: any) { return x as unknown as number; }\n", 1);
    try expect_count(.typescript, "function r(x: any) { return x as unknown as Response; }\n", 0);
    try expect_count(.typescript, "function g(x: any) { return (x as Foo) + 1; }\n", 1);
}

test "an assignment expression judges its assigned value rather than its target" {
    const quiet_sources = [_][]const u8{
        "function a(o: any, v: any) { return ((o as any).k = v); }\n",
        "function b(o: any, v: any) { return (o.k = v); }\n",
        "function c(o: any, n: number) { const app = (o.app = { id: n + 1 }); return app; }\n",
        "function d(o: any, n: number) { const app = { id: n + 1 }; return app; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.typescript, source, 0);
    }

    try expect_count(.typescript, "function e(o: any, n: number) { return (o.k = n * 2); }\n", 1);
}

test "non-null, optional, and keyword-named calls forward their arguments" {
    const quiet_sources = [_][]const u8{
        "function a(f: any, x: number) { return f!(x + 1); }\n",
        "function b(f: any, x: number) { return f(x + 1); }\n",
        "function c(f: any, x: number) { return f?.(x + 1); }\n",
        "function d(x: number) { return of(x + 1); }\n",
        "function e(c: any) { return c![c!.length - 1]; }\n",
        "function g(c: any) { return c[c.length - 1]; }\n",
        "function h(r: any, i: any) { return r.pop()!(i as string); }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.typescript, source, 0);
    }
}

test "a cast on a function or class expression stays quiet" {
    const quiet_sources = [_][]const u8{
        "function a(x: number) { return ((v: number) => v * x) as T; }\n",
        "function b(x: number) { return ((v: number) => v) as T; }\n",
        "function c(B: any) { return (class W extends B { m(v: number) { return v; } }) as T; }\n",
    };

    for (quiet_sources) |source| {
        try expect_count(.typescript, source, 0);
    }
}

test "an immediately invoked function expression forwards at the outer return" {
    const iife = "function a(x) { return function () { var y = x * 2; return y; }(); }\n";
    const passed = "function b(x) { return g(function () { var y = x * 2; return y; }); }\n";

    try expect_count(.javascript, iife, 1);
    try expect_count(.javascript, passed, 1);
}

test "yield star delegates rather than multiplying" {
    try expect_count(.javascript, "function* a(g) { return yield* g(); }\n", 0);
    try expect_count(.javascript, "function* b(g) { return yield g(); }\n", 0);
    try expect_count(.typescript, "function* c(foo: any) { return (yield * foo())!; }\n", 0);
}

test "increment on a field or across lines does not step the base variable" {
    const field = "function a(p) { let program = p.get(); ++program.used; return program; }\n";
    const bare_lines =
        "function b(p) {\n    const data = p.get()\n    data.a++\n" ++
        "    data.b++\n    return data\n}\n";
    const semicolons =
        "function c(p) {\n    const data = p.get();\n    data.a++;\n" ++
        "    data.b++;\n    return data;\n}\n";

    try expect_count(.javascript, field, 0);
    try expect_count(.javascript, bare_lines, 0);
    try expect_count(.javascript, semicolons, 0);
    try expect_count(.javascript, "function d(n) { let k = n; ++k; return k; }\n", 1);
}

test "unparenthesized return sequences judge only the last element" {
    try expect_count(.javascript, "function a(x, y) { return x = y + 1, y; }\n", 0);
    try expect_count(.javascript, "function b(x, y) { return (x = y + 1, y); }\n", 0);
    try expect_count(.javascript, "function c(y) { let z = 0; return z += y, z; }\n", 1);
    try expect_count(.javascript, "function d(y) { let z = 0; return (z += y, z); }\n", 1);
}

test "a returned compound assignment computes a value" {
    try expect_count(.javascript, "function a(n) { let total = 0; return total += n; }\n", 1);
    try expect_count(.javascript, "function b(n) { let t = 0; t += n; return t; }\n", 1);
    try expect_count(
        .javascript,
        "function c(r, n) { return r += 1 == n ? 'a' : 'b'; }\n",
        0,
    );
    try expect_count(.javascript, "function d(r, n) { return r += 1 == n ? 1 : 2; }\n", 1);
}

test "an expression bodied arrow with a ternary or assignment body is judged" {
    try expect_count(.javascript, "const a = (x) => x ? x + 1 : 0;\n", 1);
    try expect_count(.javascript, "const b = (x) => x = x * 2;\n", 1);
    try expect_count(.javascript, "const c = (x) => x + 1;\n", 1);
    try expect_count(.javascript, "const d = (x) => x += 1;\n", 1);
    try expect_count(.javascript, "const e = (x) => x ? x : 0;\n", 0);
}

test "bound lambdas nested inside a returned value keep their own returns" {
    const source_first =
        "function a() { return function () { const f = (v) => { return v * 2; }; " ++
        "return f; }; }\n";

    const source_second =
        "function b() { const r = function () { const f = (v) => { return v * 2; }; " ++
        "return f; }; return r; }\n";

    const source_third = "function c() { return { compare: (x, y) => { return y - x; } }; }\n";

    const source_fourth =
        "function d() { const r = { compare: (x, y) => { return y - x; } }; return r; }\n";

    const source_fifth = "function e() { return (v) => { return v * 2; }; }\n";

    try expect_count(.javascript, source_first, 1);
    try expect_count(.javascript, source_second, 1);
    try expect_count(.javascript, source_third, 1);
    try expect_count(.javascript, source_fourth, 1);
    try expect_count(.javascript, source_fifth, 0);
}

test "var declarations are function scoped while let declarations are block scoped" {
    try expect_count(.javascript, "function a(s) { for (var i = 0; s; ++i) {} return i; }\n", 1);
    try expect_count(.javascript, "function b(s) { var i = 0; for (; s; ++i) {} return i; }\n", 1);
    try expect_count(.javascript, "function c(s) { if (s) { var y = s * 2; } return y; }\n", 1);
    try expect_count(
        .javascript,
        "function d(s) { let i = 0; for (let i = 0; s; ++i) {} return i; }\n",
        0,
    );
    try expect_count(
        .javascript,
        "function e(s) { let y = 0; if (s) { let y = s * 2; } return y; }\n",
        0,
    );
}

test "short circuit assignments do not clear an earlier computation" {
    const cases = [_]struct { []const u8, u32 }{
        .{ "function a(n, c) { let r = n * 2; c && (r = 0); return r; }\n", 1 },
        .{ "function b(n, c) { let r = n * 2; c || (r = 0); return r; }\n", 1 },
        .{ "function e(n, c) { let r = n * 2; c ?? (r = 0); return r; }\n", 1 },
        .{ "function d(n, c) { let r = n * 2; if (c) r = 0; return r; }\n", 1 },
        .{ "function f(n, c) { let r = n * 2; (r = 0) && c; return r; }\n", 0 },
    };

    for (cases) |held| {
        try expect_count(.javascript, held[0], held[1]);
    }
}

test "only an immediately preceding sibling assertion passes a return" {
    const braced = "function a(n) {\n    if (n) { assert(n); }\n    return n * 2;\n}\n";
    const unbraced = "function b(n) {\n    if (n) assert(n);\n    return n * 2;\n}\n";

    const nested =
        "function c(n) {\n    const x = n * 2;\n    const f = () => { assert(x); };\n" ++
        "    return x;\n}\n";

    const guarded = "function e(n, dev) {\n    dev && assert(n);\n    return n * 2;\n}\n";
    const direct = "function d(n) {\n    assert(n);\n    return n * 2;\n}\n";
    const node_ok = "function f(n) {\n    assert.ok(n);\n    return n * 2;\n}\n";

    const braced_argument =
        "function g(n) {\n    invariant(n, { ok: true });\n\n    return n * 2;\n}\n";

    const console_direct = "function h(n) {\n    console.assert(n);\n    return n * 2;\n}\n";
    const nested_callee = "function k(n) {\n    get_fn(assert(n))();\n    return n * 2;\n}\n";

    try expect_count(.javascript, braced, 1);
    try expect_count(.javascript, unbraced, 1);
    try expect_count(.javascript, nested, 1);
    try expect_count(.javascript, guarded, 1);
    try expect_count(.javascript, direct, 0);
    try expect_count(.javascript, node_ok, 0);
    try expect_count(.javascript, braced_argument, 0);
    try expect_count(.javascript, console_direct, 1);
    try expect_count(.javascript, nested_callee, 1);
}

test "angle bracket type assertions match as casts" {
    try expect_count(.typescript, "function a(x: unknown) { return <number>x; }\n", 1);
    try expect_count(.typescript, "function b(x: unknown) { return x as number; }\n", 1);
    try expect_count(
        .typescript,
        "function e(fn: any, ms: number) { return <number>setTimeout(fn, ms); }\n",
        1,
    );
    try expect_count(
        .typescript,
        "function g(fn: any, ms: number) { return <any>setTimeout(fn, ms); }\n",
        0,
    );
    try expect_count(.typescript, "function c(x: number) { return <T>{ a: x + 1 }; }\n", 0);
    try expect_count(.typescript, "function d(x: number) { return { a: x + 1 } as T; }\n", 0);
    try expect_count(.typescript, "function f() { return <number>0; }\n", 0);
}

test "satisfies checks a type without casting" {
    try expect_count(.typescript, "function a(x: number) { return x satisfies number; }\n", 0);
    try expect_count(.typescript, "function b(x: number) { return x; }\n", 0);
    try expect_count(
        .typescript,
        "function c(x: number) { return (x + 1) satisfies number; }\n",
        1,
    );
    try expect_count(
        .typescript,
        "function d(x: number) { const y = x * 2; return y satisfies number; }\n",
        1,
    );
}

test "parseInt and parseFloat are numeric conversions while method Number is not" {
    try expect_count(.javascript, "function a(x) { return parseInt(x * 2, 10); }\n", 1);
    try expect_count(.javascript, "function b(x) { return Number(x * 2); }\n", 1);
    try expect_count(.javascript, "function c(x) { return Number.parseFloat(x * 2); }\n", 1);
    try expect_count(.javascript, "function e(x) { return Number.parseInt(x * 2, 10); }\n", 1);
    try expect_count(
        .typescript,
        "function f(o: any) { const k = parseFloat(o.get('a') as string); return k; }\n",
        1,
    );
    try expect_count(.javascript, "function d(api, x) { return api.Number(x * 2); }\n", 0);
    try expect_count(.javascript, "function g(api, x) { return api.parseInt(x * 2, 10); }\n", 0);
}

test "this field paths restate bounds mentioned by assertions" {
    const source =
        "class C {\n    next() {\n        assert(this.count < 10);\n        log(this);\n" ++
        "        return this.count + 1;\n    }\n    step(queue) {\n" ++
        "        assert(queue.count < 10);\n        log(queue);\n" ++
        "        return queue.count + 1;\n    }\n}\n";

    const scaled =
        "class C {\n    next() {\n        assert(this.count < 10);\n        log(this);\n" ++
        "        return this.count * 2;\n    }\n}\n";

    try expect_count(.javascript, source, 0);
    try expect_count(.javascript, scaled, 1);
}

test "an assignment in a bare block clears an earlier computation" {
    try expect_count(.javascript, "function a(n) { let x = n * 2; { x = 0; } return x; }\n", 0);
    try expect_count(.javascript, "function b(n) { let x = n * 2; x = 0; return x; }\n", 0);
    try expect_count(.javascript, "function c(n) { let x = n * 2; { let x = 0; } return x; }\n", 1);
}

test "a lambda on the right of an augmented assignment is silent" {
    const source = "let s = 0;\ns += (x) => x * 4;\nconst t = (x) => x * 4;\n";

    try expect_count(.javascript, source, 1);
    try expect_count(.typescript, source, 1);
}

test "expression bodied arrows get the restated bound pass" {
    try expect_count(.javascript, "const a = (x) => (assert(x < 10), x + 1);\n", 0);
    try expect_count(.javascript, "function b(x) { assert(x < 10); return x + 1; }\n", 0);
    try expect_count(.javascript, "const c = (x) => (assert(x < 10), log(x), x * 2);\n", 1);
}

test "logical assignments track computed writes without clearing earlier ones" {
    try expect_count(.javascript, "function a(n) { let x = n; x ??= n * 2; return x; }\n", 1);
    try expect_count(.javascript, "function b(n) { let x = n; x ||= n * 2; return x; }\n", 1);
    try expect_count(.javascript, "function c(n) { let x = n; x &&= n * 2; return x; }\n", 1);
    try expect_count(.javascript, "function d(n) { let x = n; x = n * 2; return x; }\n", 1);
    try expect_count(.javascript, "function e(n) { let x = n; x ??= 0; return x; }\n", 0);
    try expect_count(.javascript, "function f(n) { let x = n * 2; x ??= 0; return x; }\n", 1);
}

test "multiplication after a non-null assertion computes a value" {
    try expect_count(.typescript, "const a = (x: number) => x! * 2;\n", 1);
    try expect_count(.typescript, "const b = (x: number) => x * 2;\n", 1);
}

test "hoisted writes are followed through parentheses and non-null assertions" {
    try expect_count(.typescript, "function a(n: number) { const x = n * 2; return (x); }\n", 1);
    try expect_count(.typescript, "function b(n: number) { const x = n * 2; return x!; }\n", 1);
    try expect_count(.typescript, "function c(n: number) { const x = n * 2; return x; }\n", 1);
    try expect_count(.typescript, "function d(n: number) { const x = n * 2; return ((x)!); }\n", 1);
    try expect_count(
        .typescript,
        "function e(n: number) { const x = n * 2; assert(x > 0); log(x); return (x)!; }\n",
        0,
    );
}

test "tagged templates forward arguments and return runtime values" {
    try expect_count(.javascript, "function a(x) { return tag`${x + 1}`; }\n", 0);
    try expect_count(.javascript, "function b(x) { return tag(x + 1); }\n", 0);
    try expect_count(.javascript, "const c = (x) => x.y`a` * 2;\n", 1);
    try expect_count(.javascript, "const d = (x) => x.y(1) * 2;\n", 1);
}

test "typescript return type aliases are followed up to depth four" {
    const simple =
        "type Count = number;\nfunction a(n: number): Count { return n * 2; }\n" ++
        "function b(n: number): number { return n * 2; }\n";

    const exported =
        "export type Count = number;\nfunction a(n: number): Count | null { return n * 2; }\n";

    const chained =
        "type A = number;\ntype B = A;\ntype C = B;\ntype D = C;\n" ++
        "function f(n: number): D { return n * 2; }\n";

    const non_numeric = "type Label = string;\nfunction f(n: number): Label { return n * 2; }\n";

    try expect_count(.typescript, simple, 2);
    try expect_count(.typescript, exported, 1);
    try expect_count(.typescript, chained, 1);
    try expect_count(.typescript, non_numeric, 0);
}

test "destructuring declarations and assignments match each target slot" {
    try expect_count(.javascript, "function a(n) { const [p, q] = [n * 2, n]; return p; }\n", 1);
    try expect_count(
        .javascript,
        "function b(n) { let p, q; [p, q] = [n * 2, n]; return p; }\n",
        1,
    );
    try expect_count(.javascript, "function c(n) { const { v } = { v: n * 2 }; return v; }\n", 1);
    try expect_count(.javascript, "function d(n) { const p = n * 2; return p; }\n", 1);
    try expect_count(
        .javascript,
        "function e(n) { let v; ({ v } = { v: n * 2 }); return v; }\n",
        1,
    );
    try expect_count(.javascript, "function f(n) { const [, q] = [n, n * 2]; return q; }\n", 1);
    try expect_count(
        .javascript,
        "function g(n) { const { a: [p] } = { a: [n * 2] }; return p; }\n",
        1,
    );
    try expect_count(.javascript, "function h(n) { const [p, q] = [n * 2, n]; return q; }\n", 0);
    try expect_count(
        .javascript,
        "function i(n) { const { a, b } = { a: n * 2, b: n }; return b; }\n",
        0,
    );
}

test "lambdas bound through members, indexes, parens, and casts report under TS026" {
    try expect_count(.javascript, "obj.b = (x) => x * 2;\n", 1);
    try expect_count(.javascript, "this.c = (x) => x * 2;\n", 1);
    try expect_count(.javascript, "handlers[\"d\"] = (x) => x * 2;\n", 1);
    try expect_count(.javascript, "exports.i = (x) => { return x * 2; };\n", 1);
    try expect_count(.javascript, "const e = ((x) => x * 2);\n", 1);
    try expect_count(.typescript, "const j = ((x: number) => x * 2) as F;\n", 1);
    try expect_count(.typescript, "const k = ((x: number) => x * 2) satisfies F;\n", 1);
    try expect_count(.javascript, "call((x) => x * 2);\n", 0);

    var source_python = try testing.analyze(
        assert_return_value,
        .python,
        "class C:\n    def __init__(self):\n        self.f = lambda x: x * 2\n",
    );

    defer source_python.deinit();

    try std.testing.expectEqual(@as(u32, 1), source_python.count());
}

test "logical assignment right-hand rebinding does not clear an earlier computation" {
    const reported = [_][]const u8{
        "function a(n, c) { let r = n * 2; c &&= (r = 0); return r; }\n",
        "function b(n, c) { let r = n * 2; c ||= (r = 0); return r; }\n",
        "function d(n, c) { let r = n * 2; c ??= (r = 0); return r; }\n",
        "function e(n, o) { let r = n * 2; o.k ??= (r = 0); return r; }\n",
        "function i(n, c) { let r = n * 2; c ||= r = 0; return r; }\n",
    };

    for (reported) |source| {
        try expect_count(.javascript, source, 1);
        try expect_count(.typescript, source, 1);
    }

    try expect_count(
        .javascript,
        "function j(n, c) { let r = n * 2; c = (r = 0); return r; }\n",
        0,
    );
}

test "named function expressions are reporting units under TS026" {
    const source =
        "const read = function readSector(sector) { return sector * 2; };\n" ++
        "call(function named(sector) { return sector * 2; });\n" ++
        "call((sector) => { return sector * 2; });\n";

    var findings = try testing.analyze(assert_return_value, .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "readSector") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "named") != null);
}

test "TIGER-1873 a function whose whole body is an assignment to its own operand is checked" {
    const quiet = "const first = () => y = y;\nconst second = (y) => (y = y);\n" ++
        "const third = (y) => { return y = y; };\n";

    const computed = "const first = (y) => (y = y * 2);\n";

    try expect_count(.javascript, quiet, 0);
    try expect_count(.typescript, quiet, 0);
    try expect_count(.javascript, computed, 1);
    try expect_count(.typescript, computed, 1);
}
