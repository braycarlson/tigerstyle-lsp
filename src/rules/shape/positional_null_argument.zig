const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assertion = @import("../assertion.zig");
const positional_null_imported = @import("positional_null_imported.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Calls = scylla.Calls;
const Context = @import("../context.zig");
const ImportedCalls = assertion.assert_side_effects.ImportedCalls;
const Language = scylla.Language;
const PythonClassDef = scylla.python.ClassDef;
const PythonFunctionDef = scylla.python.FunctionDef;
const PythonParameter = scylla.python.Parameter;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const ZigView = scylla.zig.View;

const DataclassKind = enum {
    disabled,
    enabled,
    none,
};

const DecoratorRange = struct {
    first: ?PythonView,
    target: u32,
};

const DirectClass = union(enum) {
    found: PythonClassDef,
    imported,
    unknown,
};

const FieldNames = struct {
    count: u32,
    names: [fields_max][]const u8,

    fn add(field_names: *FieldNames, name: []const u8) void {
        assert(field_names.count <= fields_max);
        assert(name.len > 0);

        if (field_names.contains(name)) return;
        if (field_names.count >= fields_max) return;

        field_names.names[field_names.count] = name;
        field_names.count += 1;
    }

    fn contains(field_names: *const FieldNames, name: []const u8) bool {
        assert(field_names.count <= fields_max);
        assert(name.len > 0);

        for (field_names.names[0..field_names.count]) |held| {
            if (std.mem.eql(u8, held, name)) return true;
        }

        return false;
    }
};

const PythonReceiver = struct {
    class: PythonClassDef,
    is_class_object: bool,
    skip_self: bool,
};

const PythonTarget = union(enum) {
    fields: u32,
    function: struct {
        function: PythonFunctionDef,
        skip_receiver: u32,
    },
    imported: positional_null_imported.Signature,
    lambda: PythonView,
};

const ScriptExprWork = struct {
    depth: u8,
    node: View,
};

const ScriptTargets = struct {
    count: u32,
    items: [script_targets_max]View,

    const empty: ScriptTargets = .{
        .count = 0,
        .items = undefined,
    };

    fn add(targets: *ScriptTargets, view: View) void {
        assert(targets.count <= script_targets_max);
        assert(view == .javascript);

        if (targets.count >= script_targets_max) return;

        for (targets.items[0..targets.count]) |held| {
            if (held.index() == view.index()) return;
        }

        targets.items[targets.count] = view;
        targets.count += 1;
    }

    fn merge(targets: *ScriptTargets, other: *const ScriptTargets) void {
        assert(targets.count <= script_targets_max);
        assert(other.count <= script_targets_max);

        for (other.items[0..other.count]) |held| targets.add(held);
    }
};

const ScriptVisited = struct {
    count: u32,
    names: [script_visited_max]Span,

    const empty: ScriptVisited = .{
        .count = 0,
        .names = undefined,
    };

    fn add(visited: *ScriptVisited, name: Span) bool {
        assert(name.length > 0);
        assert(visited.count <= script_visited_max);

        for (visited.names[0..visited.count]) |held| {
            if (held.offset == name.offset) return false;
        }

        if (visited.count >= script_visited_max) return false;

        visited.names[visited.count] = name;
        visited.count += 1;

        assert(visited.count <= script_visited_max);

        return true;
    }
};

const Spellings = struct {
    found: u32,
    from: u32,
    source: []const u8,
    word: []const u8,

    fn init(context: *const Context, word: []const u8) Spellings {
        const source = context.source;

        assert(source.len <= std.math.maxInt(u32));
        assert(word.len > 0);

        return .{
            .found = @intCast(std.mem.find(u8, source, word) orelse source.len),
            .from = 0,
            .source = source,
            .word = word,
        };
    }

    fn stand_in(spellings: *Spellings, span: Span) bool {
        const source = spellings.source;

        assert(span.end() <= source.len);
        assert(spellings.from <= spellings.found);

        const is_stale = span.offset < spellings.from or span.offset > spellings.found;

        if (is_stale) {
            const found = std.mem.findPos(u8, source, span.offset, spellings.word);

            spellings.from = span.offset;
            spellings.found = @intCast(found orelse source.len);
        }

        return spellings.found + spellings.word.len <= span.end();
    }
};

const ZigCallee = struct {
    skip_receiver: u32,
    view: View,
};

pub const AssignedMember = struct {
    object: Binding,
    property: Span,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"If an argument can be `null`, it should be named so that the meaning of " ++
                "`null` literal at the call site is clear.\"",
        },
    },
    .code = "TS063",
    .default_on = false,
    .description = "A null literal passed by position hides what parameter is omitted; name " ++
        "the argument at the call site.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "positional-null-argument",
    .severity = .information,
    .summary = "Name a `null` argument instead of passing it by position",
    .url = "",
};

const alias_depth_max: u32 = 4;
const ancestor_depth_max: u32 = 128;
const bases_max: u32 = 16;
const class_depth_max: u32 = 8;
const decorators_max: u32 = 32;
const fields_max: u32 = 32;
const identifiers_max: u32 = 32;
const message = "the null literal is passed by position; name the argument at the call site";
const literal_depth_max: u32 = 8;
pub const member_key_length_max: u32 = 128;
const member_key_separator = ".";
const parameters_max: u32 = scylla.limits.parameter_count_max;
const script_alias_depth_max: u8 = 8;
const script_expression_work_max: u32 = 32;
const script_targets_max: u32 = 32;
const script_visited_max: u32 = 32;
const type_unwrap_max: u32 = 8;
const wrapper_depth_max: u32 = 8;

pub fn run(context: *const Context, sink: *Sink) void {
    const null_word = null_literal_of(context.front.language) orelse return;
    if (!has_declarations(context)) return;
    if (context.front.language == .zig) return run_zig(context, null_word, sink);

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;

        assert(view.category() == .call);

        switch (context.front.language) {
            .python => check_python_call(context, view, sink),
            .javascript, .typescript => check_script_call(context, view, sink),
            .go, .odin, .rust => check_general_call(context, null_word, view, sink),
            .css, .markup, .zig => unreachable,
        }
    }
}

fn run_zig(context: *const Context, null_word: []const u8, sink: *Sink) void {
    assert(context.front.language == .zig);
    assert(null_word.len > 0);

    var pending: ImportedCalls = .empty;
    var calls = context.views(.call);
    var spellings: Spellings = .init(context, null_word);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;
        if (!spellings.stand_in(view.span())) continue;

        const call = view.as_call() orelse continue;
        const name_token = call.name_token() orelse continue;

        if (pending.is_full()) report_pending(context, null_word, &pending, sink);

        if (resolve_general_callee(context, call, name_token) == null) {
            const name = context.front_text(name_token);
            if (name.len == 0) continue;
            if (is_assertion_helper(name)) continue;

            pending.add(context, call, name_token);
        } else {
            pending.add_accepted(name_token);
        }
    }

    report_pending(context, null_word, &pending, sink);
}

fn report_pending(
    context: *const Context,
    null_word: []const u8,
    pending: *ImportedCalls,
    sink: *Sink,
) void {
    assert(context.front.language == .zig);
    assert(null_word.len > 0);

    pending.resolve(context, zig_is_native);

    for (0..pending.count) |position| {
        const name_token = pending.accepted_at(@intCast(position)) orelse continue;

        report_positional_nulls(context, null_word, name_token, sink);
    }

    pending.count = 0;
}

fn zig_is_native(function: View) bool {
    assert(function == .zig);
    assert(function.as_function() != null);

    return !zig_is_foreign(function.zig);
}

fn null_literal_of(language: Language) ?[]const u8 {
    return switch (language) {
        .go, .odin => "nil",
        .javascript, .typescript, .zig => "null",
        .python, .rust => "None",
        .css, .markup => null,
    };
}

fn has_declarations(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (context.imports != null) {
        if (context.front.language == .python) return true;
        if (context.front.language == .zig) return true;
    }

    if (context.tables.functions().len > 0) return true;
    if (context.front.nodes_of(.function).len > 0) return true;
    if (context.front.nodes_of(.lambda).len > 0) return true;
    if (context.front.language == .python) return context.front.nodes_of(.@"struct").len > 0;
    return false;
}

fn check_python_call(context: *const Context, view: View, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(view.category() == .call);

    const target = python_resolve_call(context, view) orelse
        python_resolve_imported_call(context, view) orelse return;

    assert(switch (target) {
        .fields => |count| count <= fields_max,
        .function => |held| held.skip_receiver <= 1,
        .imported => |held| held.named_first <= held.named_end,
        .lambda => |held| held.kind() == .lambda,
    });

    const call = view.python.as_call() orelse return;
    var arguments = call.arguments();

    for (0..view.node_count()) |position| {
        const argument = arguments.next() orelse break;
        if (argument.kind() == .starred) break;

        const none_node = python_null_argument(argument) orelse continue;
        const index: u32 = @intCast(position);

        const namable = switch (target) {
            .fields => |count| index < count,
            .function => |held| python_parameter_namable(held.function, .{
                .positional_index = index,
                .skip_receiver = held.skip_receiver,
            }),
            .imported => |held| held.is_namable(index),
            .lambda => |held| python_lambda_parameter_namable(held, index),
        };

        if (namable) sink.report(none_node.span(), message);
    }
}

fn python_null_argument(argument: PythonView) ?PythonView {
    assert(argument.index() < argument.node_count());
    assert(argument.token_start() <= argument.token_end());

    var current = argument;

    for (0..wrapper_depth_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse return null;
    }

    const constant = current.as_constant() orelse return null;
    if (constant.literal_class() != .none) return null;
    return current;
}

fn python_passes_null(view: View) bool {
    assert(view.category() == .call);
    assert(view.index() < view.node_count());

    const call = view.python.as_call() orelse return false;
    var arguments = call.arguments();

    for (0..view.node_count()) |_| {
        const argument = arguments.next() orelse return false;
        if (argument.kind() == .starred) return false;
        if (python_null_argument(argument) != null) return true;
    }

    return false;
}

fn python_lambda_parameter_namable(lambda: PythonView, positional_index: u32) bool {
    assert(lambda.kind() == .lambda);
    assert(lambda.index() < lambda.node_count());

    var parameters = lambda.children_of(.arg);
    var seen_positional: u32 = 0;

    for (0..parameters_max) |_| {
        const parameter = parameters.next() orelse return false;
        const class = python_lambda_parameter_class(&.{ .argument = parameter, .lambda = lambda });

        switch (class) {
            .positional, .positional_only => {
                if (seen_positional == positional_index) return class == .positional;

                seen_positional += 1;
            },
            .positional_rest => return false,
            .keyword, .keyword_rest => return false,
        }
    }

    return false;
}

fn python_lambda_parameter_class(
    options: *const struct { argument: PythonView, lambda: PythonView },
) PythonParameter {
    assert(options.lambda.kind() == .lambda);
    assert(options.argument.kind() == .arg);

    const start = options.argument.token_start();
    var positions = options.lambda.positions();
    var class: PythonParameter = .positional;
    var comma_after_star = false;
    var seen_slash = false;

    for (0..options.lambda.token_end() - options.lambda.token_start() + 1) |_| {
        const position = positions.next() orelse break;
        const kind = options.lambda.token_kind(position);
        if (kind == .colon) break;

        if (position < start) {
            switch (kind) {
                .comma => if (class == .positional_rest) {
                    comma_after_star = true;
                },
                .slash => seen_slash = true,
                .star => {
                    class = .positional_rest;
                    comma_after_star = false;
                },
                .star_star => class = .keyword_rest,
                else => {},
            }

            continue;
        }

        if (class == .positional) {
            if (!seen_slash) {
                if (kind == .slash) return .positional_only;
            }
        }
    }

    if (class == .positional_rest) {
        if (comma_after_star) return .keyword;
    }

    return class;
}

fn python_parameter_namable(
    function: PythonFunctionDef,
    options: struct { positional_index: u32, skip_receiver: u32 },
) bool {
    assert(function.view.index() < function.view.node_count());
    assert(options.skip_receiver <= 1);

    var parameters = function.parameters();
    var remaining_skip = options.skip_receiver;
    var seen_positional: u32 = 0;

    for (0..parameters_max) |_| {
        const parameter = parameters.next() orelse return false;
        const class: PythonParameter = function.parameter_class(&parameter);

        switch (class) {
            .positional, .positional_only => {
                if (remaining_skip > 0) {
                    remaining_skip -= 1;

                    continue;
                }

                if (seen_positional == options.positional_index) return class == .positional;

                seen_positional += 1;
            },
            .positional_rest => return false,
            .keyword, .keyword_rest => return false,
        }
    }

    return false;
}

fn python_resolve_call(context: *const Context, view: View) ?PythonTarget {
    assert(context.front.language == .python);
    assert(view.category() == .call);

    const call = view.as_call() orelse return null;
    const name_token = call.name_token() orelse return null;
    const name = context.front_text(name_token);
    if (name.len == 0) return null;
    if (is_assertion_helper(name)) return null;
    if (is_python_context_exit(name)) return null;

    if (call.receiver()) |receiver| {
        return python_resolve_attribute_call(context, &.{
            .name = name,
            .receiver = receiver,
            .view = view,
        });
    }

    const callee = call.callee() orelse return null;
    return python_resolve_bare_call(context, callee);
}

fn python_resolve_imported_call(context: *const Context, view: View) ?PythonTarget {
    assert(context.front.language == .python);
    assert(view.category() == .call);

    if (!python_passes_null(view)) return null;

    const call = view.as_call() orelse return null;
    const name_token = call.name_token() orelse return null;
    const name = context.front_text(name_token);
    if (name.len == 0) return null;
    if (is_assertion_helper(name)) return null;
    if (is_python_context_exit(name)) return null;

    const callee = call.callee() orelse return null;
    const head = positional_null_imported.python_import_head(callee) orelse return null;
    const binding = resolve_binding(context, head) orelse return null;
    if (binding.class != .import) return null;

    const signature = positional_null_imported.python_signature(context, callee) orelse return null;
    return .{ .imported = signature };
}

fn is_python_context_exit(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "__exit__")) return true;
    return std.mem.eql(u8, name, "__aexit__");
}

fn python_resolve_bare_call(context: *const Context, callee: View) ?PythonTarget {
    assert(context.front.language == .python);
    assert(callee.index() < context.front.node_count());

    if (callee.python.kind() != .name_node) return null;

    const binding = resolve_binding(context, callee.span()) orelse return null;
    if (binding.node >= context.front.node_count()) return null;
    if (python_may_hold_a_value(context, callee.python)) return null;

    const declared = context.view(binding.node).declaring_of();

    switch (binding.class) {
        .function, .method => {
            const function = declared.python.as_function() orelse return null;
            return .{ .function = .{ .function = function, .skip_receiver = 0 } };
        },
        .constant, .local => {
            const lambda = python_binding_lambda(context, binding) orelse return null;
            return .{ .lambda = lambda };
        },
        .parameter => {
            const receiver = python_self_receiver(context, binding.node) orelse return null;
            if (!receiver.is_class_object) return null;
            return python_class_constructor(context, receiver.class);
        },
        .type => {
            const class = declared.python.as_class() orelse return null;
            return python_class_constructor(context, class);
        },
        .field, .import, .other, .variant => return null,
    }
}

fn python_may_hold_a_value(context: *const Context, callee: PythonView) bool {
    assert(callee.kind() == .name_node);
    assert(callee.span().end() <= context.source.len);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return false,
    };

    const candidates = safety.no_recursion_python.declaration_candidates(context, semantic, callee);

    for (candidates.slice()) |node| {
        const declared = context.view(node).declaring_of().python;
        const assign = declared.as_assign() orelse continue;
        const value = assign.value() orelse continue;
        if (value.unwrap_parenthesized().kind() != .lambda) return true;
    }

    return false;
}

fn python_binding_lambda(context: *const Context, binding: Binding) ?PythonView {
    assert(context.front.language == .python);
    assert(binding.node < context.front.node_count());

    const declared = context.view(binding.node).declaring_of().python;
    const assign = declared.as_assign() orelse return null;
    var targets = assign.targets();
    var matched = false;

    for (0..declared.node_count()) |_| {
        const target = targets.next() orelse break;
        if (target.kind() != .name_node) continue;

        if (target.span().offset == binding.name.offset) {
            matched = true;

            break;
        }
    }

    if (!matched) return null;

    var value = assign.value() orelse return null;

    for (0..wrapper_depth_max) |_| {
        if (value.kind() != .parenthesized) break;

        value = value.child_first() orelse return null;
    }

    if (value.kind() != .lambda) return null;
    return value;
}

fn python_resolve_attribute_call(
    context: *const Context,
    options: *const struct { name: []const u8, receiver: View, view: View },
) ?PythonTarget {
    assert(context.front.language == .python);
    assert(options.view.category() == .call);
    assert(options.receiver.index() < context.front.node_count());
    assert(options.name.len > 0);

    const resolved = python_resolve_receiver(context, &.{
        .receiver = options.receiver,
        .view = options.view,
    }) orelse return null;

    return python_resolve_class_member(context, resolved, options.name);
}

fn python_resolve_receiver(
    context: *const Context,
    options: *const struct { receiver: View, view: View },
) ?PythonReceiver {
    assert(context.front.language == .python);
    assert(options.view.category() == .call);
    assert(options.receiver.index() < context.front.node_count());

    if (options.receiver.python.kind() == .name_node) {
        return python_resolve_named_receiver(context, &.{
            .receiver = options.receiver,
            .view = options.view,
        });
    }

    if (options.receiver.python.kind() == .call) {
        if (python_is_super_call(context, options.receiver.python)) {
            return python_resolve_super_receiver(context, options.receiver.python);
        }

        switch (python_call_direct_class(context, options.receiver.python)) {
            .found => |class| return .{
                .class = class,
                .is_class_object = false,
                .skip_self = false,
            },
            .imported => return null,
            .unknown => {},
        }
    }

    const type_name = context.tables.receiver_type_of(&.{
        .node = options.view,
        .receiver = options.receiver,
    }) orelse return null;

    const class = python_unique_class_named(context, type_name) orelse return null;
    return .{ .class = class, .is_class_object = false, .skip_self = false };
}

fn python_is_super_call(context: *const Context, call_view: PythonView) bool {
    assert(context.front.language == .python);
    assert(call_view.kind() == .call);

    const call = call_view.as_call() orelse return false;
    const callee = call.callee() orelse return false;
    if (callee.kind() != .name_node) return false;
    if (!std.mem.eql(u8, context.span_text(callee.span()), "super")) return false;
    return resolve_binding(context, callee.span()) == null;
}

fn python_resolve_super_receiver(
    context: *const Context,
    call_view: PythonView,
) ?PythonReceiver {
    assert(context.front.language == .python);
    assert(call_view.kind() == .call);

    const call = call_view.as_call() orelse return null;
    var keywords = call.keywords();
    if (keywords.next() != null) return null;

    var arguments = call.arguments();
    const first = arguments.next();
    if (first == null) return python_enclosing_super_receiver(context, call_view);

    const second = arguments.next() orelse return null;
    if (arguments.next() != null) return null;

    const start_class = switch (python_type_expression_class(context, first.?)) {
        .found => |class| class,
        .imported, .unknown => return null,
    };

    const is_class_object = python_expression_is_class_object(context, second);

    return .{ .class = start_class, .is_class_object = is_class_object, .skip_self = true };
}

fn python_enclosing_super_receiver(
    context: *const Context,
    node: PythonView,
) ?PythonReceiver {
    assert(context.front.language == .python);
    assert(node.index() < context.front.node_count());

    var current = node.parent();

    for (0..ancestor_depth_max) |_| {
        const held = current orelse return null;
        if (held.kind() == .class_def) return null;

        if (held.as_function()) |method| {
            const block = held.parent() orelse return null;
            if (block.kind() != .block) return null;

            const class_view = block.parent() orelse return null;
            const class = class_view.as_class() orelse return null;
            if (python_has_decorator(context, held, "staticmethod")) return null;

            const is_class_object = python_has_decorator(context, held, "classmethod") or
                python_is_class_dunder(context, method);

            return .{ .class = class, .is_class_object = is_class_object, .skip_self = true };
        }

        current = held.parent();
    }

    return null;
}

fn python_expression_is_class_object(context: *const Context, expression: PythonView) bool {
    assert(context.front.language == .python);
    assert(expression.index() < context.front.node_count());

    if (expression.kind() != .name_node) return false;

    const binding = resolve_binding(context, expression.span()) orelse return false;
    if (binding.class == .type) return true;
    if (binding.class != .parameter) return false;
    if (binding.node >= context.front.node_count()) return false;

    const receiver = python_self_receiver(context, binding.node) orelse return false;
    return receiver.is_class_object;
}

fn python_resolve_named_receiver(
    context: *const Context,
    options: *const struct { receiver: View, view: View },
) ?PythonReceiver {
    assert(context.front.language == .python);
    assert(options.view.category() == .call);
    assert(options.receiver.python.kind() == .name_node);

    const binding = resolve_binding(context, options.receiver.span()) orelse return null;
    if (binding.node >= context.front.node_count()) return null;

    switch (binding.class) {
        .import => return null,
        .type => {
            const declared = context.view(binding.node).declaring_of();
            const class = declared.python.as_class() orelse return null;
            return .{ .class = class, .is_class_object = true, .skip_self = false };
        },
        .parameter => {
            if (python_self_receiver(context, binding.node)) |self_receiver| return self_receiver;

            const argument = context.view(binding.node).python.as_argument() orelse return null;

            if (argument.annotation()) |annotation| {
                switch (python_type_expression_class(context, annotation)) {
                    .found => |class| return .{
                        .class = class,
                        .is_class_object = false,
                        .skip_self = false,
                    },
                    .imported => if (annotation.kind() != .subscript) return null,
                    .unknown => {},
                }
            }
        },
        .local, .constant => {
            switch (python_local_direct_class(context, binding.node)) {
                .found => |class| return .{
                    .class = class,
                    .is_class_object = false,
                    .skip_self = false,
                },
                .imported => return null,
                .unknown => {},
            }
        },
        .field, .function, .method, .other, .variant => return null,
    }

    const type_name = context.tables.receiver_type_of(&.{
        .node = options.view,
        .receiver = options.receiver,
    }) orelse return null;

    const class = python_unique_class_named(context, type_name) orelse return null;
    return .{ .class = class, .is_class_object = false, .skip_self = false };
}

fn python_self_receiver(context: *const Context, binding_node: u32) ?PythonReceiver {
    assert(context.front.language == .python);
    assert(binding_node < context.front.node_count());

    const argument = context.view(binding_node).python;
    if (argument.kind() != .arg) return null;

    const arguments = argument.parent() orelse return null;
    if (arguments.kind() != .arguments) return null;

    const method_view = arguments.parent() orelse return null;
    const method = method_view.as_function() orelse return null;
    var parameters = method.parameters();
    const first = parameters.next() orelse return null;
    if (first.view.index() != argument.index()) return null;

    const block = method_view.parent() orelse return null;
    if (block.kind() != .block) return null;

    const class_view = block.parent() orelse return null;
    const class = class_view.as_class() orelse return null;
    if (python_has_decorator(context, method_view, "staticmethod")) return null;

    const is_class_object = python_has_decorator(context, method_view, "classmethod") or
        python_is_class_dunder(context, method);

    return .{ .class = class, .is_class_object = is_class_object, .skip_self = false };
}

fn python_is_class_dunder(context: *const Context, method: PythonFunctionDef) bool {
    assert(context.front.language == .python);
    assert(method.view.index() < context.front.node_count());

    if (python_is_method_named(context, method, "__new__")) return true;
    return python_is_method_named(context, method, "__init_subclass__");
}

fn python_is_method_named(
    context: *const Context,
    method: PythonFunctionDef,
    expected: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(method.view.index() < context.front.node_count());
    assert(expected.len > 0);

    const name_token = method.name_token() orelse return false;
    return std.mem.eql(u8, context.front_text(name_token), expected);
}

fn python_local_direct_class(context: *const Context, binding_node: u32) DirectClass {
    assert(context.front.language == .python);
    assert(binding_node < context.front.node_count());

    const declared = context.view(binding_node).declaring_of().python;
    const assign = declared.as_assign() orelse return .unknown;

    if (assign.annotation()) |annotation| {
        const typed = python_type_expression_class(context, annotation);
        if (typed != .unknown) return typed;
    }

    const value = assign.value() orelse return .unknown;
    if (value.kind() != .call) return .unknown;
    return python_call_direct_class(context, value);
}

fn python_call_direct_class(context: *const Context, call_view: PythonView) DirectClass {
    assert(context.front.language == .python);
    assert(call_view.kind() == .call);

    const call = call_view.as_call() orelse return .unknown;
    const callee = call.callee() orelse return .unknown;
    if (python_callee_class_parameter(context, callee)) |class| return .{ .found = class };
    return python_type_expression_class(context, callee);
}

fn python_callee_class_parameter(context: *const Context, callee: PythonView) ?PythonClassDef {
    assert(context.front.language == .python);
    assert(callee.index() < context.front.node_count());

    if (callee.kind() != .name_node) return null;

    const binding = resolve_binding(context, callee.span()) orelse return null;
    if (binding.class != .parameter) return null;
    if (binding.node >= context.front.node_count()) return null;

    const receiver = python_self_receiver(context, binding.node) orelse return null;
    if (!receiver.is_class_object) return null;
    return receiver.class;
}

fn python_type_expression_class(context: *const Context, expression: PythonView) DirectClass {
    assert(context.front.language == .python);
    assert(expression.index() < context.front.node_count());

    const target = if (expression.kind() == .subscript)
        expression.child_first() orelse return .unknown
    else
        expression;

    if (target.kind() != .name_node) return .unknown;

    const binding = resolve_binding(context, target.span()) orelse return .unknown;
    if (binding.class == .import) return .imported;
    if (binding.class != .type) return .unknown;
    if (binding.node >= context.front.node_count()) return .unknown;

    const declared = context.view(binding.node).declaring_of();
    const class = declared.python.as_class() orelse return .unknown;
    return .{ .found = class };
}

fn python_unique_class_named(context: *const Context, name: []const u8) ?PythonClassDef {
    assert(context.front.language == .python);
    assert(name.len > 0);

    var classes = context.nodes().nodes_of(&.{ .category = .@"struct", .name = name });
    var found: ?PythonClassDef = null;

    for (0..context.front.node_count()) |_| {
        const view = classes.next() orelse break;
        const class = view.python.as_class() orelse continue;
        if (found != null) return null;

        found = class;
    }

    return found;
}

fn python_resolve_class_member(
    context: *const Context,
    receiver: PythonReceiver,
    name: []const u8,
) ?PythonTarget {
    assert(context.front.language == .python);
    assert(receiver.class.view.index() < context.front.node_count());
    assert(name.len > 0);

    if (!receiver.is_class_object) {
        if (!receiver.skip_self) {
            if (std.mem.eql(u8, name, "__class__")) {
                return python_class_constructor(context, receiver.class);
            }
        }
    }

    if (receiver.skip_self) {
        if (std.mem.eql(u8, name, "__init__")) {
            return python_super_init(context, receiver.class, receiver.is_class_object);
        }
    }

    if (python_class_method(context, receiver.class, name, receiver.skip_self)) |method| {
        const skip_receiver = python_method_skip_receiver(
            context,
            method,
            receiver.is_class_object,
        );

        return .{ .function = .{ .function = method, .skip_receiver = skip_receiver } };
    }

    if (!receiver.is_class_object) return null;
    if (receiver.skip_self) return null;

    const nested = python_nested_class(context, receiver.class, name) orelse return null;
    return python_class_constructor(context, nested);
}

fn python_super_init(
    context: *const Context,
    class: PythonClassDef,
    is_class_object: bool,
) ?PythonTarget {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());

    var queue: [class_depth_max]PythonClassDef = undefined;
    var head: u32 = 0;
    var tail: u32 = 0;

    python_push_local_bases(context, class, &queue, &tail);

    for (0..class_depth_max) |_| {
        if (head >= tail) break;

        const current = queue[head];
        head += 1;

        if (python_class_direct_method(context, current, "__init__")) |function_init| {
            const skip_receiver = python_method_skip_receiver(
                context,
                function_init,
                is_class_object,
            );

            return .{ .function = .{ .function = function_init, .skip_receiver = skip_receiver } };
        }

        switch (python_dataclass_kind(context, current.view)) {
            .enabled => {
                if (is_class_object) return null;

                const count = python_dataclass_field_count(context, current);
                if (count == 0) return null;
                return .{ .fields = count };
            },
            .disabled => return null,
            .none => {},
        }

        python_push_local_bases(context, current, &queue, &tail);
    }

    return null;
}

fn python_method_skip_receiver(
    context: *const Context,
    method: PythonFunctionDef,
    is_class_object: bool,
) u32 {
    assert(context.front.language == .python);
    assert(method.view.index() < context.front.node_count());

    if (python_has_decorator(context, method.view, "staticmethod")) return 0;
    if (python_has_decorator(context, method.view, "classmethod")) return 1;
    if (python_is_method_named(context, method, "__new__")) return 0;
    if (python_is_method_named(context, method, "__init_subclass__")) return 1;
    if (is_class_object) return 0;
    return 1;
}

fn python_class_method(
    context: *const Context,
    class: PythonClassDef,
    name: []const u8,
    skip_self: bool,
) ?PythonFunctionDef {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());
    assert(name.len > 0);

    var queue: [class_depth_max]PythonClassDef = undefined;
    var head: u32 = 0;
    var tail: u32 = 0;

    if (skip_self) {
        python_push_local_bases(context, class, &queue, &tail);
    } else {
        queue[0] = class;
        tail = 1;
    }

    for (0..class_depth_max) |_| {
        if (head >= tail) break;

        const current = queue[head];
        head += 1;

        if (python_class_direct_method(context, current, name)) |method| return method;

        python_push_local_bases(context, current, &queue, &tail);
    }

    return null;
}

fn python_class_direct_method(
    context: *const Context,
    class: PythonClassDef,
    name: []const u8,
) ?PythonFunctionDef {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());
    assert(name.len > 0);

    const body = class.body() orelse return null;
    var functions = context.nodes().nodes_of(&.{
        .category = .function,
        .name = name,
        .place = .{ .parent = body.index() },
    });

    var found: ?PythonFunctionDef = null;

    for (0..functions.candidates.remaining) |_| {
        const function = functions.next() orelse break;

        found = function.python.as_function() orelse continue;
    }

    return found;
}

fn python_nested_class(
    context: *const Context,
    class: PythonClassDef,
    name: []const u8,
) ?PythonClassDef {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());
    assert(name.len > 0);

    const body = class.body() orelse return null;
    const nested = context.nodes().first(&.{
        .category = .@"struct",
        .name = name,
        .place = .{ .parent = body.index() },
    }) orelse return null;

    return nested.python.as_class();
}

fn python_class_constructor(context: *const Context, class: PythonClassDef) ?PythonTarget {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());

    var queue: [class_depth_max]PythonClassDef = undefined;
    var head: u32 = 0;
    var tail: u32 = 1;

    queue[0] = class;

    for (0..class_depth_max) |_| {
        if (head >= tail) break;

        const current = queue[head];
        head += 1;

        if (python_class_direct_method(context, current, "__init__")) |function_init| {
            return .{ .function = .{ .function = function_init, .skip_receiver = 1 } };
        }

        switch (python_dataclass_kind(context, current.view)) {
            .enabled => {
                const count = python_dataclass_field_count(context, current);
                if (count == 0) return null;
                return .{ .fields = count };
            },
            .disabled => return null,
            .none => {},
        }

        if (python_is_named_tuple(context, current)) {
            const count = python_named_tuple_field_count(context, current);
            if (count == 0) return null;
            return .{ .fields = count };
        }

        if (python_class_direct_method(context, current, "__new__")) |function_new| {
            return .{ .function = .{ .function = function_new, .skip_receiver = 1 } };
        }

        python_push_local_bases(context, current, &queue, &tail);
    }

    return null;
}

fn python_push_local_bases(
    context: *const Context,
    class: PythonClassDef,
    queue: *[class_depth_max]PythonClassDef,
    tail: *u32,
) void {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());
    assert(tail.* <= class_depth_max);

    var bases = class.bases();

    for (0..bases_max) |_| {
        const base = bases.next() orelse break;
        const resolved = switch (python_type_expression_class(context, base)) {
            .found => |held| held,
            .imported, .unknown => continue,
        };

        var seen = false;

        for (queue[0..tail.*]) |existing| {
            if (existing.view.index() == resolved.view.index()) {
                seen = true;

                break;
            }
        }

        if (seen) continue;
        if (tail.* >= class_depth_max) break;

        queue[tail.*] = resolved;
        tail.* += 1;
    }
}

fn python_dataclass_field_count(context: *const Context, class: PythonClassDef) u32 {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());

    var chain: [class_depth_max]PythonClassDef = undefined;
    var count: u32 = 1;
    var cursor: u32 = 0;

    chain[0] = class;

    for (0..class_depth_max) |_| {
        if (cursor >= count) break;

        const current = chain[cursor];
        cursor += 1;

        var bases = current.bases();

        for (0..bases_max) |_| {
            const base = bases.next() orelse break;
            const resolved = switch (python_type_expression_class(context, base)) {
                .found => |held| held,
                .imported, .unknown => continue,
            };

            if (python_dataclass_kind(context, resolved.view) != .enabled) continue;
            if (python_class_in_slice(chain[0..count], resolved)) continue;
            if (count >= class_depth_max) break;

            chain[count] = resolved;
            count += 1;
        }
    }

    var fields: FieldNames = .{ .count = 0, .names = undefined };

    for (0..count) |step| {
        const current = chain[count - 1 - step];

        python_collect_class_fields(context, current, true, &fields);
    }

    return fields.count;
}

fn python_class_in_slice(classes: []const PythonClassDef, target: PythonClassDef) bool {
    assert(classes.len <= class_depth_max);
    assert(target.view.index() < target.view.node_count());

    for (classes) |held| {
        if (held.view.index() == target.view.index()) return true;
    }

    return false;
}

fn python_named_tuple_field_count(context: *const Context, class: PythonClassDef) u32 {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());

    var fields: FieldNames = .{ .count = 0, .names = undefined };

    python_collect_class_fields(context, class, false, &fields);

    return fields.count;
}

fn python_collect_class_fields(
    context: *const Context,
    class: PythonClassDef,
    dataclass_mode: bool,
    fields: *FieldNames,
) void {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());
    assert(fields.count <= fields_max);

    const body = class.body() orelse return;
    var children = body.children();

    for (0..body.node_count()) |_| {
        const child = children.next() orelse break;
        if (child.kind() != .ann_assign) continue;

        const assign = child.as_assign() orelse continue;
        var targets = assign.targets();
        const target = targets.next() orelse continue;
        if (target.kind() != .name_node) continue;

        const annotation = assign.annotation() orelse continue;
        if (python_annotation_names(context, annotation, "ClassVar")) continue;

        if (dataclass_mode) {
            if (python_annotation_names(context, annotation, "KW_ONLY")) break;

            if (assign.value()) |value| {
                if (python_field_excluded(context, value)) continue;
            }
        }

        const name = context.span_text(target.span());
        if (name.len == 0) continue;

        fields.add(name);
    }
}

fn python_annotation_names(
    context: *const Context,
    annotation: PythonView,
    wanted: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(annotation.index() < context.front.node_count());
    assert(wanted.len > 0);

    if (annotation.as_constant()) |constant| {
        if (constant.literal_class() != .text) return false;

        const content = context.span_text(constant.content_span(context.source));
        return python_text_annotation_names(&.{ .content = content, .wanted = wanted });
    }

    const base = if (annotation.kind() == .subscript)
        annotation.child_first() orelse return false
    else
        annotation;

    return python_expression_ends_with(context, base, wanted);
}

fn python_text_annotation_names(
    options: *const struct { content: []const u8, wanted: []const u8 },
) bool {
    assert(options.wanted.len > 0);
    assert(options.content.len <= std.math.maxInt(u32));

    const bracket = std.mem.findScalar(u8, options.content, '[') orelse options.content.len;
    const head = std.mem.trim(u8, options.content[0..bracket], &std.ascii.whitespace);
    if (std.mem.eql(u8, head, options.wanted)) return true;

    const dot = std.mem.findScalarLast(u8, head, '.') orelse return false;
    return std.mem.eql(u8, head[dot + 1 ..], options.wanted);
}

fn python_field_excluded(context: *const Context, value: PythonView) bool {
    assert(context.front.language == .python);
    assert(value.index() < context.front.node_count());

    const call = value.as_call() orelse return false;
    const callee = call.callee() orelse return false;
    if (!python_expression_ends_with(context, callee, "field")) return false;

    if (python_call_keyword_is(context, call, &.{
        .expected_value = "False",
        .keyword_name = "init",
    })) return true;

    return python_call_keyword_is(context, call, &.{
        .expected_value = "True",
        .keyword_name = "kw_only",
    });
}

fn python_dataclass_kind(context: *const Context, class_view: PythonView) DataclassKind {
    assert(context.front.language == .python);
    assert(class_view.kind() == .class_def);

    const range = python_own_decorators(class_view);
    var current = range.first;

    for (0..decorators_max) |_| {
        const decorator = current orelse break;
        if (decorator.index() >= range.target) break;

        assert(decorator.kind() == .decorator);

        current = decorator.sibling_next();

        const expression = decorator.child_first() orelse continue;

        if (expression.as_call()) |call| {
            const callee = call.callee() orelse continue;
            if (!python_is_dataclass_callee(context, callee)) continue;

            if (python_call_keyword_is(context, call, &.{
                .expected_value = "False",
                .keyword_name = "init",
            })) return .disabled;

            if (python_call_keyword_is(context, call, &.{
                .expected_value = "True",
                .keyword_name = "kw_only",
            })) return .disabled;

            return .enabled;
        }

        if (python_is_dataclass_callee(context, expression)) return .enabled;
    }

    return .none;
}

fn python_is_dataclass_callee(context: *const Context, expression: PythonView) bool {
    assert(context.front.language == .python);
    assert(expression.index() < context.front.node_count());

    if (expression.kind() == .name_node) {
        if (!std.mem.eql(u8, context.span_text(expression.span()), "dataclass")) return false;

        if (resolve_binding(context, expression.span())) |binding| {
            return binding.class == .import;
        }

        return true;
    }

    if (expression.kind() == .attribute) {
        const last = python_last_identifier(expression) orelse return false;
        return std.mem.eql(u8, context.front_text(last), "dataclass");
    }

    return false;
}

fn python_is_named_tuple(context: *const Context, class: PythonClassDef) bool {
    assert(context.front.language == .python);
    assert(class.view.index() < context.front.node_count());

    var bases = class.bases();

    for (0..bases_max) |_| {
        const base = bases.next() orelse break;

        if (base.kind() == .name_node) {
            if (!std.mem.eql(u8, context.span_text(base.span()), "NamedTuple")) continue;

            if (resolve_binding(context, base.span())) |binding| {
                if (binding.class != .import) continue;
            }

            return true;
        }

        if (base.kind() == .attribute) {
            const last = python_last_identifier(base) orelse continue;
            if (std.mem.eql(u8, context.front_text(last), "NamedTuple")) return true;
        }
    }

    return false;
}

fn python_has_decorator(
    context: *const Context,
    definition: PythonView,
    wanted: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(definition.index() < context.front.node_count());
    assert(wanted.len > 0);

    const range = python_own_decorators(definition);
    var current = range.first;

    for (0..decorators_max) |_| {
        const decorator = current orelse break;
        if (decorator.index() >= range.target) break;

        assert(decorator.kind() == .decorator);

        current = decorator.sibling_next();

        const expression = decorator.child_first() orelse continue;
        if (python_expression_ends_with(context, expression, wanted)) return true;
    }

    return false;
}

fn python_own_decorators(definition: PythonView) DecoratorRange {
    assert(definition.index() < definition.node_count());

    const held: View = .{ .python = definition };
    var decorators = held.attributes_before();
    const first = decorators.next() orelse {
        return .{ .first = null, .target = definition.index() };
    };

    assert(first.python.kind() == .decorator);

    return .{ .first = first.python, .target = definition.index() };
}

fn python_call_keyword_is(
    context: *const Context,
    call: scylla.python.Call,
    options: *const struct { expected_value: []const u8, keyword_name: []const u8 },
) bool {
    assert(call.view.index() < context.front.node_count());
    assert(options.keyword_name.len > 0);
    assert(options.expected_value.len > 0);

    var keywords = call.keywords();

    for (0..call.view.node_count()) |_| {
        const keyword = keywords.next() orelse break;
        const name_token = keyword.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(name_token), options.keyword_name)) continue;

        const value = keyword.value() orelse continue;
        if (std.mem.eql(u8, context.span_text(value.span()), options.expected_value)) return true;
    }

    return false;
}

fn python_expression_ends_with(
    context: *const Context,
    expression: PythonView,
    wanted: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(expression.index() < context.front.node_count());
    assert(wanted.len > 0);

    if (expression.kind() == .name_node) {
        return std.mem.eql(u8, context.span_text(expression.span()), wanted);
    }

    if (expression.kind() == .attribute) {
        const last = python_last_identifier(expression) orelse return false;
        return std.mem.eql(u8, context.front_text(last), wanted);
    }

    return false;
}

fn python_last_identifier(expression: PythonView) ?u32 {
    assert(expression.index() < expression.node_count());
    assert(expression.kind() == .attribute);

    var positions = expression.positions_of(.identifier);
    var last: ?u32 = null;

    for (0..identifiers_max) |_| {
        last = positions.next() orelse break;
    }

    return last;
}

fn check_script_call(context: *const Context, view: View, sink: *Sink) void {
    assert(view == .javascript);
    assert(view.category() == .call);

    const call = view.as_call() orelse return;
    var targets: ScriptTargets = .empty;

    script_resolve_call(context, call, &targets);

    if (targets.count == 0) return;

    var arguments = call.arguments();

    for (0..view.node_count()) |index| {
        const argument = arguments.next() orelse break;
        if (argument.javascript.kind() == .spread_element) break;

        const null_node = script_null_argument(context, argument) orelse continue;
        if (script_targets_bind_rest(context, &targets, @intCast(index))) continue;

        sink.report(null_node.span(), message);
    }
}

fn script_resolve_call(context: *const Context, call: View.Call, targets: *ScriptTargets) void {
    assert(call.view == .javascript);
    assert(targets.count == 0);

    const raw_callee = call.callee() orelse return;
    const callee = script_unwrap_expression(raw_callee);
    const is_new = call.view.javascript.kind() == .new_expression;

    switch (callee.javascript.kind()) {
        .arrow_function, .function_expression, .generator_function => {
            if (script_has_body(callee)) targets.add(callee);
        },
        .super => script_resolve_super_constructor(context, call.view, targets),
        .this => if (is_new) script_resolve_this_constructor(context, call.view, targets),
        .identifier_node => script_resolve_identifier_call(
            context,
            .{ .call_view = call.view, .callee = callee, .is_new = is_new },
            targets,
        ),
        .member_expression => script_resolve_member_call(
            context,
            .{ .call = call, .callee = callee, .is_new = is_new },
            targets,
        ),
        .subscript_expression => script_resolve_subscript_call(
            context,
            .{ .call = call, .callee = callee, .is_new = is_new },
            targets,
        ),
        else => {},
    }
}

fn script_resolve_identifier_call(
    context: *const Context,
    options: struct { call_view: View, callee: View, is_new: bool },
    targets: *ScriptTargets,
) void {
    assert(options.callee == .javascript);
    assert(options.callee.javascript.kind() == .identifier_node);

    if (script_in_with_body(options.call_view)) return;

    const name = context.span_text(options.callee.span());
    if (name.len == 0) return;
    if (is_assertion_helper(name)) return;

    const binding = resolve_binding(context, options.callee.span()) orelse return;
    if (binding.node >= context.front.node_count()) return;

    if (options.is_new) {
        if (script_resolve_constructor_binding(context, binding, targets)) return;
    }

    var visited: ScriptVisited = .empty;
    var local: ScriptTargets = .empty;

    if (script_resolve_expression_targets(context, options.callee, &visited, &local)) {
        targets.merge(&local);
    }
}

fn script_resolve_member_call(
    context: *const Context,
    options: struct { call: View.Call, callee: View, is_new: bool },
    targets: *ScriptTargets,
) void {
    assert(options.callee == .javascript);
    assert(options.callee.javascript.kind() == .member_expression);

    const member = options.callee.javascript.as_member() orelse return;
    const property = member.property() orelse return;
    const property_name = context.span_text(property.span());
    if (property_name.len == 0) return;
    if (is_assertion_helper(property_name)) return;

    const raw_receiver = member.object() orelse return;
    const receiver: View = .{ .javascript = raw_receiver };

    script_resolve_method_targets(
        context,
        .{ .call_view = options.call.view, .name = property_name },
        targets,
    );

    if (targets.count > 0) return;

    script_resolve_property_targets(
        context,
        &.{ .is_new = options.is_new, .name = property_name, .receiver = receiver },
        targets,
    );
}

fn script_resolve_subscript_call(
    context: *const Context,
    options: struct { call: View.Call, callee: View, is_new: bool },
    targets: *ScriptTargets,
) void {
    assert(options.callee == .javascript);
    assert(options.callee.javascript.kind() == .subscript_expression);

    const raw_receiver = options.callee.javascript.child_first() orelse return;
    const receiver: View = .{ .javascript = raw_receiver };

    if (options.call.name_text(context.source)) |property_name| {
        if (property_name.len == 0) return;
        if (is_assertion_helper(property_name)) return;

        script_resolve_method_targets(
            context,
            .{ .call_view = options.call.view, .name = property_name },
            targets,
        );

        if (targets.count > 0) return;

        script_resolve_property_targets(
            context,
            &.{ .is_new = options.is_new, .name = property_name, .receiver = receiver },
            targets,
        );

        return;
    }

    const member = options.callee.javascript.as_member() orelse return;
    const raw_index = member.property() orelse return;
    const index = script_unwrap_expression(.{ .javascript = raw_index });
    if (index.javascript.kind() != .identifier_node) return;

    const key_binding = resolve_binding(context, index.span()) orelse return;

    script_resolve_computed_method_targets(
        context,
        .{
            .call_view = options.call.view,
            .key_offset = key_binding.name.offset,
            .receiver = receiver,
        },
        targets,
    );
}

fn script_resolve_method_targets(
    context: *const Context,
    options: struct { call_view: View, name: []const u8 },
    targets: *ScriptTargets,
) void {
    assert(options.call_view == .javascript);
    assert(options.name.len > 0);

    var methods: [Calls.method_targets_max]*const Calls.Function = undefined;

    for (context.tables.method_targets_of(options.call_view, &methods)) |method| {
        const method_view = context.view(method.node);
        if (script_is_accessor(context, method_view)) continue;

        if (script_method_implementation(context, method_view, options.name)) |implementation| {
            targets.add(implementation);
        }
    }
}

fn script_resolve_computed_method_targets(
    context: *const Context,
    options: struct { call_view: View, key_offset: u32, receiver: View },
    targets: *ScriptTargets,
) void {
    assert(options.call_view == .javascript);
    assert(options.key_offset < context.source.len);

    var types_buffer: [Calls.method_targets_max][]const u8 = undefined;

    const held_types = context.tables.receiver_types_of(
        &.{ .node = options.call_view, .receiver = options.receiver },
        &types_buffer,
    );

    for (held_types) |held| {
        if (held.len == 0) continue;

        var classes = context.nodes().nodes_of(&.{ .category = .@"struct", .name = held });

        for (0..context.front.node_count()) |_| {
            const class_view = classes.next() orelse break;

            if (script_computed_method_in_class(context, class_view, options.key_offset)) |method| {
                targets.add(method);
            }
        }
    }
}

fn script_computed_method_in_class(
    context: *const Context,
    class_view: View,
    key_offset: u32,
) ?View {
    assert(class_view == .javascript);
    assert(key_offset < context.source.len);

    const body = class_view.javascript.child_first_of(.class_body) orelse return null;
    var children = body.children();

    for (0..children.remaining) |_| {
        const inner = children.next() orelse break;
        const child: View = .{ .javascript = inner };
        if (inner.kind() != .method_definition) continue;
        if (!script_has_body(child)) continue;
        if (script_is_accessor(context, child)) continue;

        const computed = inner.child_first_of(.computed_property_name) orelse continue;
        const key_expression = computed.child_first() orelse continue;
        const unwrapped = script_unwrap_expression(.{ .javascript = key_expression });
        if (unwrapped.javascript.kind() != .identifier_node) continue;

        const key_binding = resolve_binding(context, unwrapped.span()) orelse continue;
        if (key_binding.name.offset == key_offset) return child;
    }

    return null;
}

fn script_resolve_property_targets(
    context: *const Context,
    options: *const struct { is_new: bool, name: []const u8, receiver: View },
    targets: *ScriptTargets,
) void {
    assert(options.receiver == .javascript);
    assert(options.name.len > 0);

    const object = script_unwrap_expression(options.receiver);
    if (object.javascript.kind() != .identifier_node) return;

    const binding = resolve_binding(context, object.span()) orelse return;
    if (binding.node >= context.front.node_count()) return;

    var found: ScriptTargets = .empty;
    var buffer: [member_key_length_max]u8 = undefined;

    var assignments = context.listed(&.{
        .name = script_member_key(&buffer, &.{
            .object = context.span_text(binding.name),
            .property = options.name,
        }),
        .role = .assigned_member,
    });

    for (0..assignments.remaining()) |_| {
        const assign = context.view(assignments.next() orelse break);
        const target = script_assigned_member(context, assign) orelse continue;
        if (target.object.name.offset != binding.name.offset) continue;
        if (!std.mem.eql(u8, context.span_text(target.property), options.name)) continue;
        if (assign.javascript.kind() != .assignment_expression) return;

        const rhs = assign.javascript.child_at(1) orelse return;
        var visited: ScriptVisited = .empty;

        if (!script_resolve_expression_targets(
            context,
            .{ .javascript = rhs },
            &visited,
            &found,
        )) return;
    }

    if (found.count > 0) {
        targets.merge(&found);

        return;
    }

    if (options.is_new) return;

    const declared = script_declaring_of(context.view(binding.node));
    const declaration = declared.as_declaration() orelse return;
    const init_value = declaration.value() orelse return;
    const unwrapped = script_unwrap_expression(init_value);
    if (unwrapped.javascript.kind() != .object) return;

    script_object_property_targets(context, unwrapped, options.name, targets);
}

fn script_object_property_targets(
    context: *const Context,
    object: View,
    name: []const u8,
    targets: *ScriptTargets,
) void {
    assert(object == .javascript);
    assert(name.len > 0);

    var children = object.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.javascript.kind() == .method_definition) {
            const position = child.name_token() orelse continue;
            if (!std.mem.eql(u8, context.front_text(position), name)) continue;
            if (script_is_accessor(context, child)) return;
            if (script_has_body(child)) targets.add(child);

            return;
        }

        if (child.javascript.kind() == .pair) {
            const key = child.javascript.child_first() orelse continue;
            if (!std.mem.eql(u8, context.span_text(key.span()), name)) continue;

            const value = child.javascript.child_at(1) orelse return;
            var visited: ScriptVisited = .empty;
            var local: ScriptTargets = .empty;

            if (script_resolve_expression_targets(
                context,
                .{ .javascript = value },
                &visited,
                &local,
            )) targets.merge(&local);

            return;
        }
    }
}

fn script_resolve_super_constructor(
    context: *const Context,
    call_view: View,
    targets: *ScriptTargets,
) void {
    assert(call_view == .javascript);
    assert(call_view.category() == .call);

    const enclosing = script_enclosing_class(call_view) orelse return;
    const ctor = script_class_constructor(context, enclosing, true) orelse return;

    targets.add(ctor);
}

fn script_resolve_this_constructor(
    context: *const Context,
    call_view: View,
    targets: *ScriptTargets,
) void {
    assert(call_view == .javascript);
    assert(call_view.javascript.kind() == .new_expression);

    const enclosing = script_enclosing_class(call_view) orelse return;
    const ctor = script_class_constructor(context, enclosing, false) orelse return;

    targets.add(ctor);
}

fn script_resolve_constructor_binding(
    context: *const Context,
    binding: Binding,
    targets: *ScriptTargets,
) bool {
    assert(binding.node < context.front.node_count());
    assert(targets.count == 0);

    const declared = script_declaring_of(context.view(binding.node));

    if (script_is_class_node(declared)) {
        if (script_class_constructor(context, declared, false)) |ctor| targets.add(ctor);

        return true;
    }

    const declaration = declared.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;
    const unwrapped = script_unwrap_expression(value);
    if (!script_is_class_node(unwrapped)) return false;

    if (script_class_constructor(context, unwrapped, false)) |ctor| targets.add(ctor);

    return true;
}

fn script_class_constructor(
    context: *const Context,
    class_view: View,
    skip_self: bool,
) ?View {
    assert(class_view == .javascript);
    assert(script_is_class_node(class_view));

    var current = class_view;

    for (0..class_depth_max) |step| {
        const counted = !skip_self or step > 0;

        if (counted) {
            if (script_direct_constructor(context, current)) |ctor| return ctor;
        }

        current = script_base_class(context, current) orelse return null;
    }

    return null;
}

fn script_direct_constructor(context: *const Context, class_view: View) ?View {
    assert(class_view == .javascript);
    assert(script_is_class_node(class_view));

    const body = class_view.javascript.child_first_of(.class_body) orelse return null;
    var children = body.children();

    for (0..children.remaining) |_| {
        const inner = children.next() orelse break;
        if (inner.kind() != .method_definition) continue;

        const child: View = .{ .javascript = inner };
        const position = child.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), "constructor")) continue;
        if (script_has_body(child)) return child;
    }

    return null;
}

fn script_base_class(context: *const Context, class_view: View) ?View {
    assert(class_view == .javascript);
    assert(script_is_class_node(class_view));

    const container = class_view.as_container() orelse return null;
    var bases = container.bases();
    const base_raw = bases.next() orelse return null;
    const base = script_unwrap_expression(base_raw);

    switch (base.javascript.kind()) {
        .identifier_node, .type_identifier => {},
        else => return null,
    }

    const binding = resolve_binding(context, base.span()) orelse return null;
    if (binding.node >= context.front.node_count()) return null;

    const declared = script_declaring_of(context.view(binding.node));
    if (script_is_class_node(declared)) return declared;

    const declaration = declared.as_declaration() orelse return null;
    const value = declaration.value() orelse return null;
    const unwrapped = script_unwrap_expression(value);
    if (script_is_class_node(unwrapped)) return unwrapped;
    return null;
}

fn script_enclosing_class(node: View) ?View {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return null;
        if (script_is_class_node(ancestor)) return ancestor;
    }

    return null;
}

fn script_is_class_node(view: View) bool {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    return switch (view.javascript.kind()) {
        .abstract_class_declaration, .class, .class_declaration => true,
        else => false,
    };
}

fn script_resolve_expression_targets(
    context: *const Context,
    root: View,
    visited: *ScriptVisited,
    targets: *ScriptTargets,
) bool {
    assert(root == .javascript);
    assert(root.span().end() <= context.source.len);

    var stack: [script_expression_work_max]ScriptExprWork = undefined;
    var count: u32 = 1;
    var local: ScriptTargets = .empty;

    stack[0] = .{ .depth = 0, .node = root };

    for (0..script_expression_work_max * 2) |_| {
        if (count == 0) {
            if (local.count == 0) return false;

            targets.merge(&local);

            return true;
        }

        count -= 1;

        const work = stack[count];
        const current = script_unwrap_expression(work.node);

        if (!script_step_expression_work(
            context,
            .{ .current = current, .depth = work.depth },
            &stack,
            &count,
            visited,
            &local,
        )) return false;
    }

    return false;
}

fn script_step_expression_work(
    context: *const Context,
    options: struct { current: View, depth: u8 },
    stack: *[script_expression_work_max]ScriptExprWork,
    count: *u32,
    visited: *ScriptVisited,
    local: *ScriptTargets,
) bool {
    assert(options.current == .javascript);
    assert(count.* <= script_expression_work_max);

    switch (options.current.javascript.kind()) {
        .arrow_function, .function_expression, .generator_function => {
            if (!script_has_body(options.current)) return false;

            local.add(options.current);

            return true;
        },
        .assignment_expression => {
            const value = options.current.javascript.child_at(1) orelse return false;

            return script_push_expression_work(stack, count, options.depth, .{
                .javascript = value,
            });
        },
        .ternary_expression => {
            const then_arm = options.current.javascript.child_at(1) orelse return false;
            const else_arm = options.current.javascript.child_at(2) orelse return false;

            if (!script_push_expression_work(stack, count, options.depth, .{
                .javascript = then_arm,
            })) {
                return false;
            }

            return script_push_expression_work(stack, count, options.depth, .{
                .javascript = else_arm,
            });
        },
        .identifier_node => return script_step_identifier_work(
            context,
            options.current,
            options.depth,
            stack,
            count,
            visited,
            local,
        ),
        else => return false,
    }
}

fn script_step_identifier_work(
    context: *const Context,
    ident: View,
    depth: u8,
    stack: *[script_expression_work_max]ScriptExprWork,
    count: *u32,
    visited: *ScriptVisited,
    local: *ScriptTargets,
) bool {
    assert(ident == .javascript);
    assert(ident.javascript.kind() == .identifier_node);

    if (depth >= script_alias_depth_max) return false;

    const binding = resolve_binding(context, ident.span()) orelse return false;
    if (binding.node >= context.front.node_count()) return false;
    if (!visited.add(binding.name)) return false;

    const declared = script_declaring_of(context.view(binding.node));

    switch (binding.class) {
        .function, .method => {
            const implementation = script_function_implementation(
                context,
                declared,
            ) orelse return false;

            local.add(implementation);

            return true;
        },
        .constant => {
            const declaration = declared.as_declaration() orelse return false;
            const value = declaration.value() orelse return false;
            return script_push_expression_work(stack, count, depth + 1, value);
        },
        .local => return script_push_mutable_binding(
            context,
            .{ .binding = binding, .declared = declared, .depth = depth + 1 },
            stack,
            count,
        ),
        .field, .import, .other, .parameter, .type, .variant => return false,
    }
}

fn script_push_mutable_binding(
    context: *const Context,
    options: struct { binding: Binding, declared: View, depth: u8 },
    stack: *[script_expression_work_max]ScriptExprWork,
    count: *u32,
) bool {
    assert(options.declared == .javascript);
    assert(count.* <= script_expression_work_max);

    const declaration = options.declared.as_declaration() orelse return false;
    var pushed: u32 = 0;

    if (declaration.value()) |init_value| {
        const unwrapped = script_unwrap_expression(init_value);
        const placeholder = unwrapped.javascript.kind() == .null or
            unwrapped.javascript.kind() == .undefined;

        if (!placeholder) {
            if (!script_push_expression_work(stack, count, options.depth, init_value)) return false;

            pushed += 1;
        }
    }

    var assignments = context.listed(&.{
        .name = context.span_text(options.binding.name),
        .role = .assigned_binding,
    });

    for (0..assignments.remaining()) |_| {
        const assign = context.view(assignments.next() orelse break);
        const target = script_assigned_binding(context, assign) orelse continue;
        if (target.name.offset != options.binding.name.offset) continue;
        if (assign.javascript.kind() != .assignment_expression) return false;

        const rhs = assign.javascript.child_at(1) orelse return false;
        if (!script_push_expression_work(stack, count, options.depth, .{ .javascript = rhs })) {
            return false;
        }

        pushed += 1;
    }

    return pushed > 0;
}

fn script_push_expression_work(
    stack: *[script_expression_work_max]ScriptExprWork,
    count: *u32,
    depth: u8,
    node: View,
) bool {
    assert(count.* <= script_expression_work_max);
    assert(node == .javascript);

    if (count.* >= script_expression_work_max) return false;

    stack[count.*] = .{ .depth = depth, .node = node };
    count.* += 1;

    return true;
}

fn script_function_implementation(context: *const Context, view: View) ?View {
    assert(view == .javascript);
    assert(view.index() < context.front.node_count());

    if (script_has_body(view)) return view;
    if (view.javascript.kind() != .function_signature) return null;

    const parent = view.parent() orelse return null;
    if (parent.javascript.kind() == .ambient_declaration) return null;

    const name_position = view.name_token() orelse return null;
    const name = context.front_text(name_position);
    var siblings = parent.children();

    for (0..siblings.remaining) |_| {
        const raw = siblings.next() orelse break;

        const sibling = if (raw.javascript.kind() == .export_statement)
            raw.child_first() orelse continue
        else
            raw;

        if (!script_has_body(sibling)) continue;

        const sibling_name = sibling.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(sibling_name), name)) return sibling;
    }

    return null;
}

fn script_method_implementation(context: *const Context, view: View, name: []const u8) ?View {
    assert(view == .javascript);
    assert(name.len > 0);

    if (script_has_body(view)) return view;

    const parent = view.parent() orelse return null;
    if (parent.javascript.kind() != .class_body) return null;

    var siblings = parent.children();

    for (0..siblings.remaining) |_| {
        const sibling = siblings.next() orelse break;
        if (sibling.javascript.kind() != .method_definition) continue;
        if (!script_has_body(sibling)) continue;
        if (script_is_accessor(context, sibling)) continue;

        const position = sibling.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(position), name)) return sibling;
    }

    return null;
}

fn script_has_body(view: View) bool {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    return switch (view.javascript.kind()) {
        .arrow_function => true,
        .function_declaration,
        .function_expression,
        .generator_function,
        .generator_function_declaration,
        .method_definition,
        => view.javascript.child_first_of(.statement_block) != null,
        else => false,
    };
}

fn script_is_accessor(context: *const Context, view: View) bool {
    assert(view == .javascript);
    assert(view.index() < context.front.node_count());

    switch (view.javascript.kind()) {
        .abstract_method_signature, .method_definition, .method_signature => {},
        else => return false,
    }

    var positions = view.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const word = context.front_text(position);
        if (std.mem.eql(u8, word, "get")) return true;
        if (std.mem.eql(u8, word, "set")) return true;
    }

    return false;
}

fn script_in_with_body(node: View) bool {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    var child = node;
    var current = node.parent();

    for (0..ancestor_depth_max) |_| {
        const held = current orelse return false;

        if (held.javascript.kind() == .with_statement) {
            const first = held.child_first() orelse return false;
            if (first.index() != child.index()) return true;
        }

        child = held;
        current = held.parent();
    }

    return false;
}

fn script_null_argument(context: *const Context, argument: View) ?View {
    assert(argument == .javascript);
    assert(argument.index() < argument.node_count());

    const unwrapped = script_unwrap_expression(argument);

    return switch (unwrapped.javascript.kind()) {
        .null => unwrapped,
        .undefined => if (resolve_binding(context, unwrapped.span()) == null)
            unwrapped
        else
            null,
        .unary_expression => if (script_is_void_literal(context, unwrapped))
            unwrapped
        else
            null,
        else => null,
    };
}

fn script_is_void_literal(context: *const Context, node: View) bool {
    assert(node == .javascript);
    assert(node.javascript.kind() == .unary_expression);

    if (!std.mem.eql(u8, context.front_text(node.token_start()), "void")) return false;

    const raw_operand = node.child_first() orelse return false;
    const operand = script_unwrap_expression(raw_operand);

    return switch (operand.javascript.kind()) {
        .false, .null, .number, .string, .true, .undefined => true,
        else => operand.as_constant() != null,
    };
}

pub fn script_assigned_binding(context: *const Context, assign: View) ?Binding {
    assert(assign == .javascript);
    assert(assign.category() == .assignment);

    const target = script_unwrap_expression(assign.child_first() orelse return null);
    if (target.javascript.kind() != .identifier_node) return null;

    return resolve_binding(context, target.span());
}

pub fn script_assigned_member(context: *const Context, assign: View) ?AssignedMember {
    assert(assign == .javascript);
    assert(assign.category() == .assignment);

    const target = script_unwrap_expression(assign.child_first() orelse return null);
    if (target.javascript.kind() != .member_expression) return null;

    const member = target.javascript.as_member() orelse return null;
    const property = member.property() orelse return null;
    if (property.span().length == 0) return null;

    const object = script_unwrap_expression(.{ .javascript = member.object() orelse return null });
    if (object.javascript.kind() != .identifier_node) return null;

    return .{
        .object = resolve_binding(context, object.span()) orelse return null,
        .property = property.span(),
    };
}

pub fn script_member_key(
    buffer: *[member_key_length_max]u8,
    options: *const struct { object: []const u8, property: []const u8 },
) []const u8 {
    assert(options.object.len > 0);
    assert(options.property.len > 0);

    var length: u32 = 0;

    for ([_][]const u8{ options.object, member_key_separator, options.property }) |part| {
        const taken: u32 = @intCast(@min(part.len, buffer.len - length));

        @memcpy(buffer[length .. length + taken], part[0..taken]);
        length += taken;
    }

    return buffer[0..length];
}

fn script_unwrap_expression(expression: View) View {
    assert(expression == .javascript);
    assert(expression.index() < expression.node_count());

    var current = expression;

    for (0..wrapper_depth_max) |_| {
        const inner: ?View = switch (current.javascript.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.child_first(),
            .type_assertion => if (current.javascript.child_at(1)) |child|
                .{ .javascript = child }
            else
                null,
            else => return current,
        };

        current = inner orelse return current;
    }

    return current;
}

fn script_declaring_of(view: View) View {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    var current = view;

    for (0..wrapper_depth_max) |_| {
        switch (current.javascript.kind()) {
            .identifier_node,
            .nested_identifier,
            .nested_type_identifier,
            .type_identifier,
            => {
                const parent = current.parent() orelse return current;

                assert(parent.index() < current.index());

                current = parent;
            },
            else => return current,
        }
    }

    return current;
}

fn script_targets_bind_rest(
    context: *const Context,
    targets: *const ScriptTargets,
    positional_index: u32,
) bool {
    assert(targets.count > 0);
    assert(targets.count <= script_targets_max);

    for (targets.items[0..targets.count]) |target| {
        if (script_function_binds_rest(context, target, positional_index)) return true;
    }

    return false;
}

fn script_function_binds_rest(
    context: *const Context,
    target: View,
    positional_index: u32,
) bool {
    assert(target == .javascript);
    assert(target.index() < context.front.node_count());

    const function = target.as_function() orelse return false;
    var parameters = function.parameters();
    var seen: u32 = 0;

    for (0..target.node_count()) |ordinal| {
        const parameter = parameters.next() orelse break;

        if (ordinal == 0) {
            if (parameter.name) |position| {
                if (std.mem.eql(u8, context.front_text(position), "this")) continue;
            }
        }

        if (parameter.variadic) return positional_index >= seen;

        seen += 1;
    }

    return false;
}

fn check_general_call(
    context: *const Context,
    null_word: []const u8,
    view: View,
    sink: *Sink,
) void {
    assert(view.category() == .call);
    assert(null_word.len > 0);

    const call = view.as_call() orelse return;
    const name_token = call.name_token() orelse return;

    if (resolve_general_callee(context, call, name_token) == null) return;

    report_positional_nulls(context, null_word, name_token, sink);
}

fn resolve_general_callee(context: *const Context, call: View.Call, name_token: u32) ?View {
    assert(call.view.category() == .call);
    assert(name_token < context.front.tokens().len);

    const name = context.front_text(name_token);
    if (name.len == 0) return null;
    if (is_assertion_helper(name)) return null;

    if (call.receiver()) |receiver| {
        return resolve_method_callee(context, &.{
            .call_view = call.view,
            .name = name,
            .receiver = receiver,
        });
    }

    const callee = call.callee() orelse return null;

    if (callee == .zig) {
        if (callee.zig.kind() == .enum_literal) {
            return zig_declaration_literal_callee(context, call.view, name);
        }
    }

    if (callee == .rust) {
        if (callee.rust.kind() == .expr_path) {
            return rust_path_callee(context, &.{
                .call_view = call.view,
                .callee = callee,
                .name = name,
                .name_token = name_token,
            });
        }
    }

    const name_span = context.front_token(name_token).span();
    if (callee.span().offset != name_span.offset) return null;
    if (callee.span().length != name_span.length) return null;

    return resolve_bare_callee(context, name_span);
}

fn resolve_method_callee(
    context: *const Context,
    options: *const struct { call_view: View, name: []const u8, receiver: View },
) ?View {
    assert(options.call_view.category() == .call);
    assert(options.receiver.index() < context.front.node_count());
    assert(options.name.len > 0);

    var types_buffer: [Calls.method_targets_max][]const u8 = undefined;

    const held_types = context.tables.receiver_types_of(
        &.{ .node = options.call_view, .receiver = options.receiver },
        &types_buffer,
    );

    for (held_types) |held| {
        const method = context.tables.method_of(&.{
            .held = held,
            .name = options.name,
        }) orelse continue;

        if (method.node >= context.front.node_count()) continue;

        const function_view = context.view(method.node);
        if (is_foreign_function(context, function_view)) continue;
        return function_view;
    }

    return null;
}

fn resolve_bare_callee(context: *const Context, name_span: Span) ?View {
    assert(name_span.length > 0);
    assert(name_span.end() <= context.source.len);

    const binding = resolve_binding(context, name_span) orelse return null;
    if (binding.node >= context.front.node_count()) return null;

    const declared = context.view(binding.node).declaring_of();

    switch (binding.class) {
        .function, .method => {
            const callable = callable_view_of(declared) orelse return null;
            if (is_foreign_function(context, callable)) return null;
            return callable;
        },
        .constant, .local => {
            const declaration = declared.as_declaration() orelse return null;
            const value = declaration.value() orelse return null;
            if (!is_callable_view(value)) return null;
            if (is_foreign_function(context, value)) return null;
            return value;
        },
        .field, .import, .other, .parameter, .type, .variant => return null,
    }
}

fn callable_view_of(view: View) ?View {
    assert(view.index() < view.node_count());

    if (is_callable_view(view)) return view;

    const parent = view.parent() orelse return null;
    if (is_callable_view(parent)) return parent;
    return null;
}

fn is_callable_view(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view.category()) {
        .function, .lambda => true,
        else => false,
    };
}

fn rust_path_callee(
    context: *const Context,
    options: *const struct { call_view: View, callee: View, name: []const u8, name_token: u32 },
) ?View {
    assert(options.call_view.category() == .call);
    assert(options.callee == .rust);
    assert(options.name_token < context.front.tokens().len);
    assert(options.name.len > 0);

    const path = options.callee.rust.child_first_of(.path) orelse return null;
    var segments = path.children_of(.path_segment);
    const first = segments.next() orelse return null;
    const second = segments.next() orelse {
        const name_span = context.front_token(options.name_token).span();
        return resolve_bare_callee(context, name_span);
    };

    _ = second;

    if (segments.next() != null) return null;

    const head_ident = first.child_first_of(.ident) orelse return null;
    const head_text = context.span_text(head_ident.span());

    const container_name: []const u8 = if (std.mem.eql(u8, head_text, "Self")) container: {
        const enclosing = options.call_view.enclosing_function() orelse return null;
        const function = context.tables.function_at(enclosing.index()) orelse return null;
        const container = function.container orelse return null;

        break :container context.span_text(container);
    } else container: {
        const binding = resolve_binding(context, head_ident.span()) orelse return null;
        if (binding.class != .type) return null;

        break :container head_text;
    };

    const method = context.tables.method_of(&.{
        .held = container_name,
        .name = options.name,
    }) orelse return null;

    if (method.node >= context.front.node_count()) return null;
    return context.view(method.node);
}

fn zig_declaration_literal_callee(
    context: *const Context,
    call_view: View,
    name: []const u8,
) ?View {
    assert(call_view == .zig);
    assert(name.len > 0);

    const unwrapped = zig_unwrap_wrappers(call_view);
    const parent = unwrapped.parent() orelse return null;

    if (zig_spelled_target_type(context, &.{ .parent = parent, .value = unwrapped })) |spelled| {
        return zig_method_from_type(context, spelled, name);
    }

    switch (parent.zig.kind()) {
        .assign => {
            const target = parent.child_first() orelse return null;
            if (target.index() == unwrapped.index()) return null;
            if (target.zig.kind() == .enum_literal) return null;

            const type_name = context.tables.receiver_type_of(&.{
                .node = call_view,
                .receiver = target,
            }) orelse return null;

            return zig_method_view(context, &.{ .container_name = type_name, .name = name });
        },
        .array_init, .struct_init, .struct_init_dot => {
            const spelled = zig_nested_target_type(context, unwrapped) orelse return null;
            return zig_method_from_type(context, spelled, name);
        },
        else => return null,
    }
}

fn zig_spelled_target_type(
    context: *const Context,
    options: *const struct { parent: View, value: View },
) ?View {
    assert(options.value == .zig);
    assert(options.parent.index() < options.value.index());

    switch (options.parent.zig.kind()) {
        .var_decl => {
            const declaration = options.parent.as_declaration() orelse return null;
            return declaration.type_of();
        },
        .container_field => {
            const field = options.parent.as_field() orelse return null;
            return field.type_of();
        },
        .@"return" => {
            const enclosing = options.parent.enclosing_function() orelse return null;
            const function = enclosing.as_function() orelse return null;
            return function.returns();
        },
        .builtin_call => {
            const builtin = options.parent.zig.token_first(.builtin) orelse return null;
            if (!std.mem.eql(u8, context.front_text(builtin), "@as")) return null;

            const spelled = options.parent.child_first() orelse return null;
            if (spelled.index() == options.value.index()) return null;
            return spelled;
        },
        .call => return zig_call_argument_type(context, &.{
            .argument = options.value,
            .outer_call_view = options.parent,
        }),
        else => return null,
    }
}

fn zig_nested_target_type(context: *const Context, literal: View) ?View {
    assert(literal == .zig);
    assert(literal.index() < context.front.node_count());

    var field_names: [literal_depth_max][]const u8 = undefined;
    var depth: u32 = 0;
    var value = literal;

    var spelled = for (0..literal_depth_max) |_| {
        const parent = value.parent() orelse return null;

        switch (parent.zig.kind()) {
            .array_init => {
                const array_type = parent.child_first() orelse return null;
                if (array_type.index() == value.index()) return null;

                break array_type.children().last() orelse return null;
            },
            .struct_init, .struct_init_dot => {
                field_names[depth] = zig_initialized_field(context, &.{
                    .literal = parent,
                    .value = value,
                }) orelse {
                    return null;
                };

                depth += 1;

                if (parent.zig.kind() == .struct_init) {
                    const struct_type = parent.child_first() orelse return null;
                    if (struct_type.index() == value.index()) return null;

                    break struct_type;
                }

                value = zig_unwrap_wrappers(parent);
            },
            else => break zig_spelled_target_type(context, &.{
                .parent = parent,
                .value = value,
            }) orelse return null,
        }
    } else return null;

    for (0..depth) |step| {
        const container = zig_container_of_type(context, spelled) orelse return null;

        spelled = zig_field_type(context, container, field_names[depth - 1 - step]) orelse {
            return null;
        };
    }

    return spelled;
}

fn zig_initialized_field(
    context: *const Context,
    options: *const struct { literal: View, value: View },
) ?[]const u8 {
    assert(options.literal == .zig);
    assert(options.value.token_start() > options.literal.token_start());

    var position = options.value.token_start();
    var equal_seen = false;

    for (options.literal.token_start()..options.value.token_start()) |_| {
        position -= 1;

        switch (options.literal.zig.token_kind(position)) {
            .comment, .doc_comment => {},
            .equal => {
                if (equal_seen) return null;

                equal_seen = true;
            },
            .identifier => return if (equal_seen) context.front_text(position) else null,
            else => return null,
        }
    }

    return null;
}

fn zig_container_of_type(context: *const Context, spelled: View) ?View {
    assert(spelled == .zig);
    assert(spelled.span().end() <= context.source.len);

    var current = spelled;

    for (0..type_unwrap_max + alias_depth_max) |_| {
        switch (current.zig.kind()) {
            .optional_type => current = current.child_first() orelse return null,
            .error_union, .ptr_type => current = current.children().last() orelse return null,
            .identifier_node => {
                const binding = resolve_binding(context, current.span()) orelse return null;
                if (binding.class != .constant) return null;
                if (binding.node >= context.front.node_count()) return null;

                const declared = context.view(binding.node).declaring_of();
                const declaration = declared.as_declaration() orelse return null;

                current = declaration.value() orelse return null;
            },
            .builtin_call => {
                const text = scan.trim_ascii(context.span_text(current.span()));
                if (!std.mem.eql(u8, text, "@This()")) return null;
                return current.ancestor_of(.@"struct") orelse context.front.root();
            },
            else => {
                if (current.as_container() == null) return null;
                return current;
            },
        }
    }

    return null;
}

fn zig_field_type(context: *const Context, container: View, name: []const u8) ?View {
    assert(container == .zig);
    assert(name.len > 0);

    var members = container.children();

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;
        if (member.zig.kind() != .container_field) continue;

        const field = member.as_field() orelse continue;
        const named = field.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(named), name)) return field.type_of();
    }

    return null;
}

fn zig_unwrap_wrappers(view: View) View {
    assert(view == .zig);
    assert(view.index() < view.node_count());

    var current = view;

    for (0..wrapper_depth_max) |_| {
        const parent = current.parent() orelse break;

        switch (parent.zig.kind()) {
            .@"catch",
            .@"comptime",
            .grouped_expression,
            .@"nosuspend",
            .@"orelse",
            .@"try",
            => current = parent,
            else => break,
        }
    }

    return current;
}

fn zig_method_from_type(context: *const Context, spelled: View, name: []const u8) ?View {
    assert(spelled == .zig);
    assert(name.len > 0);

    var current = spelled;

    for (0..type_unwrap_max) |_| {
        switch (current.zig.kind()) {
            .optional_type => current = current.child_first() orelse return null,
            .error_union, .ptr_type => current = current.children().last() orelse return null,
            else => break,
        }
    }

    if (current.zig.kind() == .builtin_call) {
        if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(current.span())), "@This()")) {
            return null;
        }

        if (zig_enclosing_container_name(context, current)) |container_name| {
            return zig_method_view(context, &.{ .container_name = container_name, .name = name });
        }

        if (current.ancestor_of(.@"struct") != null) return null;
        return zig_root_function(context, name);
    }

    if (current.zig.kind() == .identifier_node) {
        const type_name = zig_local_container_name(context, current.span()) orelse return null;
        return zig_method_view(context, &.{ .container_name = type_name, .name = name });
    }

    if (current.zig.kind() == .field_access) {
        const base = current.child_first() orelse return null;
        if (base.zig.kind() != .identifier_node) return null;
        if (zig_local_container_name(context, base.span()) == null) return null;

        const token_last = current.zig.positions_of(.identifier).last() orelse return null;

        return zig_method_view(context, &.{
            .container_name = context.front_text(token_last),
            .name = name,
        });
    }

    return null;
}

fn zig_local_container_name(context: *const Context, name_span: Span) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(name_span.end() <= context.source.len);

    var span_current = name_span;

    for (0..alias_depth_max) |_| {
        const binding = resolve_binding(context, span_current) orelse return null;
        if (binding.class != .constant) return null;
        if (binding.node >= context.front.node_count()) return null;

        const declared = context.view(binding.node).declaring_of();
        const declaration = declared.as_declaration() orelse return null;
        const value = declaration.value() orelse return null;

        if (value.as_container() != null) return context.span_text(binding.name);

        if (value.zig.kind() == .builtin_call) {
            if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(value.span())), "@This()")) {
                return null;
            }

            return zig_enclosing_container_name(context, declared) orelse
                context.span_text(binding.name);
        }

        if (value.zig.kind() == .identifier_node) {
            span_current = value.span();

            continue;
        }

        if (value.zig.kind() == .call) {
            const call = value.as_call() orelse return null;
            const callee = call.callee() orelse return null;
            if (callee.zig.kind() != .identifier_node) return null;

            const factory = resolve_bare_callee(context, callee.span()) orelse return null;
            const function = context.tables.function_at(factory.index()) orelse return null;
            const returned = function.returned orelse return null;
            return context.span_text(returned);
        }

        return null;
    }

    return null;
}

fn zig_enclosing_container_name(context: *const Context, node: View) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(node.index() < context.front.node_count());

    if (node.ancestor_of(.@"struct")) |enclosing| {
        if (enclosing.as_container()) |container| {
            if (container.name_token()) |name_token| return context.front_text(name_token);
        }

        var members = enclosing.children();
        return zig_this_alias_in_members(context, &members);
    }

    const root = context.front.root() orelse return null;
    var members = root.children();
    return zig_this_alias_in_members(context, &members);
}

fn zig_this_alias_in_members(context: *const Context, members: *View.Children) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(members.remaining <= context.front.node_count());

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;
        const declaration = member.as_declaration() orelse continue;
        const value = declaration.value() orelse continue;
        if (value.zig.kind() != .builtin_call) continue;
        if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(value.span())), "@This()")) {
            continue;
        }

        const name_token = declaration.name_token() orelse return null;
        return context.front_text(name_token);
    }

    return null;
}

fn zig_call_argument_type(
    context: *const Context,
    options: *const struct { argument: View, outer_call_view: View },
) ?View {
    assert(options.outer_call_view == .zig);
    assert(options.argument.index() > options.outer_call_view.index());

    const outer_call = options.outer_call_view.as_call() orelse return null;
    const callee = outer_call.callee() orelse return null;
    if (callee.index() == options.argument.index()) return null;

    var arguments = outer_call.arguments();
    var argument_index: ?u32 = null;

    for (0..options.outer_call_view.node_count()) |index| {
        const held = arguments.next() orelse break;

        if (held.index() == options.argument.index()) {
            argument_index = @intCast(index);

            break;
        }
    }

    const position = argument_index orelse return null;
    const resolved = zig_direct_callee(context, outer_call) orelse return null;
    const function = resolved.view.as_function() orelse return null;
    const target_index = position + resolved.skip_receiver;
    var parameters = function.parameters();

    for (0..parameters_max) |index| {
        const parameter = parameters.next() orelse return null;
        if (index == target_index) return parameter.type_of;
    }

    return null;
}

fn zig_direct_callee(context: *const Context, call: View.Call) ?ZigCallee {
    assert(call.view == .zig);
    assert(call.view.category() == .call);

    const name_token = call.name_token() orelse return null;
    const name = context.front_text(name_token);
    if (name.len == 0) return null;

    if (call.receiver()) |receiver| {
        const method_view = resolve_method_callee(context, &.{
            .call_view = call.view,
            .name = name,
            .receiver = receiver,
        }) orelse return null;

        const is_type_call = receiver.zig.kind() == .identifier_node and
            zig_local_container_name(context, receiver.span()) != null;

        return .{ .skip_receiver = if (is_type_call) 0 else 1, .view = method_view };
    }

    const callee = call.callee() orelse return null;
    if (callee.zig.kind() != .identifier_node) return null;

    const function_view = resolve_bare_callee(context, callee.span()) orelse return null;
    return .{ .skip_receiver = 0, .view = function_view };
}

fn zig_method_view(
    context: *const Context,
    options: *const struct { container_name: []const u8, name: []const u8 },
) ?View {
    assert(options.container_name.len > 0);
    assert(options.name.len > 0);

    const method = context.tables.method_of(&.{
        .held = options.container_name,
        .name = options.name,
    }) orelse return null;

    if (method.node >= context.front.node_count()) return null;

    const function_view = context.view(method.node);
    if (is_foreign_function(context, function_view)) return null;
    return function_view;
}

fn zig_root_function(context: *const Context, name: []const u8) ?View {
    assert(context.front.language == .zig);
    assert(name.len > 0);

    const root = context.front.root() orelse return null;
    var members = root.children();

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;
        const function = member.as_function() orelse continue;
        const name_token = function.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(name_token), name)) continue;
        if (is_foreign_function(context, member)) return null;
        return member;
    }

    return null;
}

fn resolve_binding(context: *const Context, name_span: Span) ?Binding {
    assert(name_span.length > 0);
    assert(name_span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(name_span) orelse return null;

    return switch (bindings.reference_at(reference_index).resolution) {
        .bound => |binding_index| bindings.at(binding_index),
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn is_foreign_function(context: *const Context, view: View) bool {
    assert(view.as_function() != null or view.category() == .lambda);
    assert(view.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    return zig_is_foreign(view.zig);
}

fn zig_is_foreign(view: ZigView) bool {
    assert(view.index() < view.tree.count());
    assert(view.token_start() <= view.token_end());

    if (zig_has_foreign_keyword(view)) return true;

    const function = view.as_function() orelse return false;
    const proto = function.prototype() orelse return false;
    return zig_has_foreign_keyword(proto);
}

fn zig_has_foreign_keyword(view: ZigView) bool {
    assert(view.index() < view.tree.count());
    assert(view.token_start() <= view.token_end());

    if (view.holds(.extern_keyword)) return true;
    if (view.holds(.export_keyword)) return true;
    return view.holds(.callconv_keyword);
}

fn is_assertion_helper(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, name, "assert")) return true;
    return std.mem.startsWith(u8, name, "expect");
}

fn report_positional_nulls(
    context: *const Context,
    null_word: []const u8,
    name_token: u32,
    sink: *Sink,
) void {
    assert(null_word.len > 0);
    assert(name_token < context.front.tokens().len);

    const name_offset = context.front_token(name_token).offset;
    const name_index = context.lexer_index_at(name_offset) orelse return;

    const open = stream.significant_next(
        context.tokens,
        .{ .from = name_index + 1, .until = @intCast(context.tokens.len) },
    ) orelse return;

    if (!context.tokens[open].is_punctuation(.paren_open)) return;

    const close = context.pairs.partner_of(open) orelse return;

    assert(open < close);
    assert(close < context.tokens.len);

    var cursor = open + 1;

    for (0..close - open) |_| {
        const start = stream.significant_next(
            context.tokens,
            .{ .from = cursor, .until = close },
        ) orelse break;

        const end = context.pairs.argument_end(start, .{ .first = open, .last = close });
        const trimmed_end = trim_end(context.tokens, .{ .end = end, .start = start });

        if (general_null_token(context, null_word, .{
            .end = trimmed_end,
            .start = start,
        })) |token| {
            sink.report(token.span(), message);
        }

        if (end >= close) break;

        cursor = end + 1;
    }
}

fn general_null_token(
    context: *const Context,
    null_word: []const u8,
    range: struct { end: u32, start: u32 },
) ?Token {
    assert(null_word.len > 0);
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var first = range.start;
    var last = range.end;

    for (0..wrapper_depth_max) |_| {
        if (first + 1 >= last) break;
        if (!tokens[first].is_punctuation(.paren_open)) break;

        const partner = context.pairs.partner_of(first) orelse break;
        if (partner != last - 1) break;

        first = stream.significant_next(tokens, .{ .from = first + 1, .until = partner }) orelse
            return null;

        last = trim_end(tokens, .{ .end = partner, .start = first });
    }

    if (first >= last) return null;

    if (first + 1 == last) {
        const token = tokens[first];
        if (std.mem.eql(u8, context.text(token), null_word)) return token;
        return null;
    }

    if (context.front.language == .rust) {
        return rust_qualified_none(context, .{ .end = last, .start = first });
    }

    return null;
}

fn rust_qualified_none(
    context: *const Context,
    range: struct { end: u32, start: u32 },
) ?Token {
    assert(context.front.language == .rust);
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = range.start;

    if (context.is_path_separator(tokens[cursor])) {
        cursor = stream.significant_next(tokens, .{ .from = cursor + 1, .until = range.end }) orelse
            return null;
    }

    var segments: [4][]const u8 = undefined;
    var segment_count: u32 = 0;
    var none_token: ?Token = null;

    for (0..8) |_| {
        if (cursor >= range.end) break;

        const token = tokens[cursor];
        if (token.kind != .identifier) return null;
        if (segment_count >= 4) return null;

        const text = context.text(token);
        segments[segment_count] = text;
        segment_count += 1;
        none_token = token;

        const after_segment = stream.significant_next(
            tokens,
            .{ .from = cursor + 1, .until = range.end },
        ) orelse {
            cursor = range.end;

            break;
        };

        cursor = after_segment;

        if (!context.is_path_separator(tokens[cursor])) return null;

        cursor = stream.significant_next(tokens, .{ .from = cursor + 1, .until = range.end }) orelse
            return null;

        if (tokens[cursor].is_punctuation(.less)) {
            cursor = rust_skip_turbofish(tokens, .{
                .start = cursor,
                .stop = range.end,
            }) orelse return null;

            if (cursor >= range.end) break;
            if (!context.is_path_separator(tokens[cursor])) return null;

            cursor = stream.significant_next(
                tokens,
                .{ .from = cursor + 1, .until = range.end },
            ) orelse return null;
        }
    }

    if (cursor < range.end) return null;
    if (!rust_segments_are_option_none(segments[0..segment_count])) return null;
    return none_token;
}

fn rust_skip_turbofish(tokens: []const Token, bounds: struct { start: u32, stop: u32 }) ?u32 {
    assert(bounds.start < bounds.stop);
    assert(tokens[bounds.start].is_punctuation(.less));

    var depth: u32 = 0;

    for (bounds.start..bounds.stop) |position| {
        const token = tokens[position];

        if (token.is_punctuation(.less)) {
            depth += 1;
        } else if (token.is_punctuation(.greater)) {
            depth -|= 1;

            if (depth == 0) {
                return stream.significant_next(
                    tokens,
                    .{ .from = @intCast(position + 1), .until = bounds.stop },
                ) orelse bounds.stop;
            }
        } else {}
    }

    return null;
}

fn rust_segments_are_option_none(segments: []const []const u8) bool {
    assert(segments.len > 0);

    if (segments.len == 1) return std.mem.eql(u8, segments[0], "None");

    if (segments.len == 2) {
        return std.mem.eql(u8, segments[0], "Option") and
            std.mem.eql(u8, segments[1], "None");
    }

    if (segments.len == 4) {
        const root = std.mem.eql(u8, segments[0], "std") or
            std.mem.eql(u8, segments[0], "core");

        return root and
            std.mem.eql(u8, segments[1], "option") and
            std.mem.eql(u8, segments[2], "Option") and
            std.mem.eql(u8, segments[3], "None");
    }

    return false;
}

fn trim_end(tokens: []const Token, options: struct { end: u32, start: u32 }) u32 {
    assert(options.start <= options.end);
    assert(options.end <= tokens.len);

    var cursor = options.end;

    for (0..options.end - options.start) |_| {
        if (Token.is_significant(tokens[cursor - 1].kind)) break;

        cursor -= 1;
    }

    assert(cursor >= options.start);
    assert(cursor <= options.end);

    return cursor;
}

test "TIGER-768 a python name another write reaches is no lambda or function call" {
    const lambda = "double = lambda a, b: (a, b)\n\n\ndef run():\n    double(1, None)\n";

    const rebound = "double = lambda a, b: (a, b)\n\n\ndef run():\n    global double\n" ++
        "    double = print\n    double(1, None)\n";

    const nested = "def run():\n    inner = lambda a, b: a\n\n    def swap():\n" ++
        "        nonlocal inner\n        inner = print\n        inner(1, None)\n\n" ++
        "    return swap\n";

    const declared = "def double(a, b):\n    return a, b\n\n\ndef run():\n" ++
        "    global double\n    double = print\n    double(1, None)\n";

    const restored = "def run():\n    held = print\n    held = lambda a, b: a\n" ++
        "    held(1, None)\n";

    try testing.expect_quiet(@This(), .python, declared);
    try testing.expect_quiet(@This(), .python, nested);
    try testing.expect_quiet(@This(), .python, rebound);
    try testing.expect_anchors(@This(), .python, lambda, &.{.{ 5, 15 }});
    try testing.expect_anchors(@This(), .python, restored, &.{.{ 4, 13 }});
}

test "TIGER-1800 a python parameter is typed through typing wrappers and isinstance" {
    const head = "from typing import Annotated, Optional, Union\nfrom boxes import Box, Mapped\n" ++
        "\n\nclass Held:\n    def run(self, value):\n        return value\n\n\n";

    const reported = [_][]const u8{
        "def run(held: Optional[Held]):\n    held.run(None)\n",
        "def run(held: Union[Held, None]):\n    held.run(None)\n",
        "def run(held: Annotated[Held, 1]):\n    held.run(None)\n",
    };

    const quiet = [_][]const u8{
        "def run(held):\n    held.run(None)\n",
        "def run(held: Box):\n    held.run(None)\n",
        "def run(held: Mapped[Held]):\n    held.run(None)\n",
        "def run(held: Union[Held, Box]):\n    held.run(None)\n",
        "def run(held: list[Held]):\n    held.run(None)\n",
        "def run(held):\n    if isinstance(held, Box):\n        held.run(None)\n",
        "def run(held):\n    if isinstance(held, Held):\n        return 1\n\n    held.run(None)\n",
    };

    const narrowed = head ++ "def run(held):\n    if isinstance(held, Held):\n" ++
        "        held.run(None)\n";

    inline for (quiet) |body| {
        try testing.expect_quiet(@This(), .python, head ++ body);
    }

    inline for (reported) |body| {
        try testing.expect_anchors(@This(), .python, head ++ body, &.{.{ 11, 14 }});
    }

    try testing.expect_anchors(@This(), .python, narrowed, &.{.{ 12, 18 }});
}

test "a zig positional null argument to a file function is reported" {
    const firing = "fn scope_open(kind: u32, parent: ?u32) void {\n    _ = kind;\n" ++
        "    _ = parent;\n}\n\nfn run() void {\n    scope_open(1, null);\n}\n";

    const named = "const ScopeOptions = struct {\n    kind: u32,\n    parent: ?u32,\n};\n\n" ++
        "fn scope_open(options: ScopeOptions) void {\n    _ = options;\n}\n\n" ++
        "fn run() void {\n    scope_open(.{ .kind = 1, .parent = null });\n}\n";

    const external = "fn run() void {\n    foreign_call(1, null);\n}\n";

    try testing.expect_anchors(@This(), .zig, firing, &.{.{ 7, 19 }});
    try testing.expect_quiet(@This(), .zig, named);
    try testing.expect_quiet(@This(), .zig, external);
}

test "a python positional None to a file function is reported and keyword None is quiet" {
    const firing = "def scope_open(kind, parent=None):\n    return kind, parent\n\n\n" ++
        "def run():\n    return scope_open(1, None)\n";

    const keyword = "def scope_open(kind, parent=None):\n    return kind, parent\n\n\n" ++
        "def run():\n    return scope_open(1, parent=None)\n";

    const external = "def run():\n    return foreign_call(1, None)\n";

    try testing.expect_anchors(@This(), .python, firing, &.{.{ 6, 26 }});
    try testing.expect_quiet(@This(), .python, keyword);
    try testing.expect_quiet(@This(), .python, external);
}

test "python unrelated method calls and shadowed bindings stay quiet" {
    const dictionary_get = "def get(name, default):\n    return default\n\n\n" ++
        "def run(held):\n    return held.get(\"a\", None)\n";

    const dictionary_pop = "class Box:\n    def pop(self, field, default):\n" ++
        "        return default\n\n\ndef run(data, field):\n    return data.pop(field, None)\n";

    const socket_close = "class Pool:\n    def close(self, reason):\n        return reason\n" ++
        "\n\ndef run(sock):\n    return sock.close(None)\n";

    const shadowed_parameter = "def send(first, second):\n    return first, second\n\n\n" ++
        "def run(send):\n    return send(1, None)\n";

    const shadowed_local = "def send(first, second):\n    return first, second\n\n\n" ++
        "def run(other):\n    send = other\n    return send(1, None)\n";

    const imported = "from external import send\n\n\ndef run():\n    return send(1, None)\n";

    const top_level_self = "class Pool:\n    def close(self, reason):\n        return reason\n" ++
        "\n\ndef run(self):\n    return self.close(None)\n";

    const imported_shadow = "from external import Pool\n\n\ndef other():\n    class Pool:\n" ++
        "        def close(self, reason):\n            return reason\n\n\n" ++
        "def run():\n    sock = Pool()\n    return sock.close(None)\n";

    try testing.expect_quiet(@This(), .python, dictionary_get);
    try testing.expect_quiet(@This(), .python, dictionary_pop);
    try testing.expect_quiet(@This(), .python, socket_close);
    try testing.expect_quiet(@This(), .python, shadowed_parameter);
    try testing.expect_quiet(@This(), .python, shadowed_local);
    try testing.expect_quiet(@This(), .python, imported);
    try testing.expect_quiet(@This(), .python, top_level_self);
    try testing.expect_quiet(@This(), .python, imported_shadow);
}

test "python resolved method calls report on self cls class and known instances" {
    const methods = "class Pool:\n    def close(self, reason):\n        return reason\n\n" ++
        "    @classmethod\n    def open(cls, parent):\n        return parent\n\n" ++
        "    def run(self):\n        self.close(None)\n\n" ++
        "    @classmethod\n    def boot(cls):\n        cls.open(None)\n\n\n" ++
        "def caller(pool: Pool):\n    pool.close(None)\n    Pool.close(pool, None)\n" ++
        "    Pool.open(None)\n    local = Pool()\n    local.close(None)\n";

    try testing.expect_anchors(@This(), .python, methods, &.{
        .{ 10, 20 },
        .{ 14, 18 },
        .{ 18, 16 },
        .{ 19, 22 },
        .{ 20, 15 },
        .{ 22, 17 },
    });
}

test "zig resolves method calls shadowed parameters and decl literals by type" {
    const unrelated_receiver = "const Pool = struct {\n" ++
        "    fn create(pool: *Pool, parent: ?u32) void {\n" ++
        "        _ = pool;\n        _ = parent;\n    }\n};\n\n" ++
        "fn run(gpa: Allocator) void {\n    gpa.create(null);\n}\n";

    const top_level_unrelated = "fn create(pool: u32, parent: ?u32) void {\n    _ = pool;\n" ++
        "    _ = parent;\n}\n\nfn run(gpa: Allocator) void {\n    gpa.create(null);\n}\n";

    const shadowed_parameter = "fn send(first: u32, second: ?u32) void {\n    _ = first;\n" ++
        "    _ = second;\n}\n\nfn run(send: *const fn (u32, ?u32) void) void {\n" ++
        "    send(1, null);\n}\n";

    const external_declaration_literal = "const Node = struct {\n" ++
        "    fn init(value: u32, parent: ?u32) Node {\n        _ = value;\n" ++
        "        _ = parent;\n        return .{};\n    }\n};\n\n" ++
        "fn run() void {\n    const other: External = .init(1, null);\n    _ = other;\n}\n";

    const resolved = "const Pool = struct {\n" ++
        "    fn create(pool: *Pool, parent: ?u32) void {\n" ++
        "        _ = pool;\n        _ = parent;\n    }\n\n" ++
        "    fn init(value: u32, parent: ?u32) Pool {\n        _ = value;\n" ++
        "        _ = parent;\n        return .{};\n    }\n};\n\n" ++
        "fn make() Pool {\n    return .init(1, null);\n}\n\n" ++
        "fn run(pool: *Pool) void {\n    const held: Pool = .init(1, null);\n" ++
        "    _ = held;\n    pool.create(null);\n    Pool.create(pool, null);\n}\n";

    try testing.expect_quiet(@This(), .zig, unrelated_receiver);
    try testing.expect_quiet(@This(), .zig, top_level_unrelated);
    try testing.expect_quiet(@This(), .zig, shadowed_parameter);
    try testing.expect_quiet(@This(), .zig, external_declaration_literal);

    try testing.expect_anchors(@This(), .zig, resolved, &.{
        .{ 15, 21 },
        .{ 19, 33 },
        .{ 21, 17 },
        .{ 22, 23 },
    });
}

test "python positional only variadic and context exit arguments stay quiet" {
    const positional_only = "def send(first, second, /):\n    return first, second\n\n\n" ++
        "def run():\n    return send(1, None)\n";

    const positional_only_mixed = "def send(first, /, second):\n    return first, second\n\n\n" ++
        "def run():\n    send(None, 2)\n    send(1, None)\n";

    const variadic = "def send(*parts):\n    return parts\n\n\n" ++
        "def run():\n    return send(1, None)\n";

    const variadic_mixed = "def send(first, second=None, *parts):\n    return first, second\n" ++
        "\n\ndef run():\n    return send(1, None, None)\n";

    const method_positional_only = "class Pool:\n    def send(self, first, second, /):\n" ++
        "        return first, second\n\n    def run(self):\n        self.send(1, None)\n" ++
        "\n\ndef caller(pool: Pool):\n    Pool.send(pool, 1, None)\n";

    const method_variadic = "class Pool:\n    def send(self, *parts):\n        return parts\n" ++
        "\n    def run(self):\n        self.send(1, None)\n";

    const context_exit = "class Guard:\n    def __exit__(self, exc_type, exc_val, exc_tb):\n" ++
        "        return False\n\n" ++
        "    async def __aexit__(self, exc_type, exc_val, exc_tb):\n        return False\n\n" ++
        "    def close(self, held):\n        self.__exit__(None, None, None)\n" ++
        "        held.__exit__(None, None, None)\n\n" ++
        "    async def aclose(self, held):\n        await self.__aexit__(None, None, None)\n" ++
        "        await held.__aexit__(None, None, None)\n";

    const starred_argument = "def send(first, second):\n    return first, second\n\n\n" ++
        "def run(items):\n    return send(*items, None)\n";

    try testing.expect_quiet(@This(), .python, positional_only);
    try testing.expect_anchors(@This(), .python, positional_only_mixed, &.{.{ 7, 13 }});
    try testing.expect_quiet(@This(), .python, variadic);
    try testing.expect_anchors(@This(), .python, variadic_mixed, &.{.{ 6, 20 }});
    try testing.expect_quiet(@This(), .python, method_positional_only);
    try testing.expect_quiet(@This(), .python, method_variadic);
    try testing.expect_quiet(@This(), .python, context_exit);
    try testing.expect_quiet(@This(), .python, starred_argument);
}

test "python class init constructors report positional None and respect parameter kinds" {
    const firing = "class Node:\n    def __init__(self, value, parent):\n" ++
        "        self.value = value\n        self.parent = parent\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const keyword = "class Node:\n    def __init__(self, value, parent=None):\n" ++
        "        self.value = value\n        self.parent = parent\n\n\n" ++
        "def run():\n    return Node(1, parent=None)\n";

    const positional_only = "class Node:\n    def __init__(self, value, parent, /):\n" ++
        "        self.value = value\n        self.parent = parent\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const variadic = "class Node:\n    def __init__(self, *parts):\n" ++
        "        self.parts = parts\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const external_base = "class Missing(Exception):\n    pass\n\n\n" ++
        "def run():\n    return Missing(None)\n";

    try testing.expect_anchors(@This(), .python, firing, &.{.{ 8, 20 }});
    try testing.expect_quiet(@This(), .python, keyword);
    try testing.expect_quiet(@This(), .python, positional_only);
    try testing.expect_quiet(@This(), .python, variadic);
    try testing.expect_quiet(@This(), .python, external_base);
}

test "python dataclass and namedtuple constructors report positional None" {
    const dataclass_bare = "@dataclass\nclass Node:\n    value: int\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const dataclass_named = "@dataclass\nclass Node:\n    value: int\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, parent=None)\n";

    const dataclass_qualified = "@dataclasses.dataclass(frozen=True)\nclass Node:\n" ++
        "    tag: ClassVar[str] = \"node\"\n    value: int\n" ++
        "    cached: int = field(init=False, default=0)\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const dataclass_excluded_second = "@dataclass\nclass Node:\n    value: int\n" ++
        "    cached: int | None = field(init=False, default=None)\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const dataclass_kw_only = "@dataclass\nclass Node:\n    value: int\n    _: KW_ONLY\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const decorator_isolated = "@dataclass\nclass First:\n    value: int\n\n\n" ++
        "class Plain:\n    value: int\n\n\n" ++
        "def run():\n    return Plain(None)\n";

    const named_tuple = "class Node(NamedTuple):\n    value: int\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const typing_named_tuple = "class Node(typing.NamedTuple):\n    value: int\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const inherited_dataclass = "@dataclass\nclass Base:\n    value: int\n\n\n" ++
        "@dataclass\nclass Child(Base):\n    parent: int | None = None\n\n\n" ++
        "def run():\n    return Child(1, None)\n";

    const dataclass_no_init = "@dataclass(init=False)\nclass Node:\n    value: int\n" ++
        "    parent: int | None = None\n\n\n" ++
        "def run():\n    return Node(1, None)\n";

    const static_method = "class Pool:\n    @staticmethod\n    def make(first, second):\n" ++
        "        return first, second\n\n    @staticmethod\n" ++
        "    def make_pos(first, second, /):\n        return first, second\n\n" ++
        "    def run(self):\n        self.make(1, None)\n        self.make_pos(1, None)\n";

    try testing.expect_anchors(@This(), .python, dataclass_bare, &.{.{ 8, 20 }});
    try testing.expect_quiet(@This(), .python, dataclass_named);
    try testing.expect_anchors(@This(), .python, dataclass_qualified, &.{.{ 10, 20 }});
    try testing.expect_quiet(@This(), .python, dataclass_excluded_second);
    try testing.expect_quiet(@This(), .python, dataclass_kw_only);
    try testing.expect_quiet(@This(), .python, decorator_isolated);
    try testing.expect_anchors(@This(), .python, named_tuple, &.{.{ 7, 20 }});
    try testing.expect_anchors(@This(), .python, typing_named_tuple, &.{.{ 7, 20 }});
    try testing.expect_anchors(@This(), .python, inherited_dataclass, &.{.{ 12, 21 }});
    try testing.expect_quiet(@This(), .python, dataclass_no_init);
    try testing.expect_anchors(@This(), .python, static_method, &.{.{ 11, 22 }});
}

test "rust resolves path and method calls without matching external paths" {
    const resolved = "struct Pool;\n\nimpl Pool {\n    fn create(parent: Option<u32>) {\n" ++
        "        let _ = parent;\n    }\n}\n\nfn run() {\n    Pool::create(None);\n}\n";

    const external_path = "fn scope_open(kind: u32, parent: Option<u32>) -> u32 {\n" ++
        "    let _ = parent;\n    kind\n}\n\nfn run() -> u32 {\n" ++
        "    other::scope_open(1, None)\n}\n";

    const bare_rust = "fn scope_open(kind: u32, parent: Option<u32>) -> u32 {\n" ++
        "    let _ = parent;\n    kind\n}\n\nfn run() -> u32 {\n" ++
        "    scope_open(1, None)\n}\n";

    const bare_go = "package fixture\n\nfunc scopeOpen(kind int, parent *int) int {\n" ++
        "\treturn kind\n}\n\nfunc run() int {\n\treturn scopeOpen(1, nil)\n}\n";

    try testing.expect_anchors(@This(), .rust, resolved, &.{.{ 10, 18 }});
    try testing.expect_quiet(@This(), .rust, external_path);
    try testing.expect_anchors(@This(), .rust, bare_rust, &.{.{ 7, 19 }});
    try testing.expect_anchors(@This(), .go, bare_go, &.{.{ 8, 22 }});
}

test "TIGER-1824 a zig decl literal in a struct literal field takes the field's type" {
    const head = "const Node = struct {\n    parent: ?*Node,\n\n" ++
        "    pub fn init(parent: ?*Node) Node {\n        return .{ .parent = parent };\n" ++
        "    }\n};\n\n" ++
        "const Holder = struct {\n    count: u32 = 0,\n    node: Node,\n};\n\n" ++
        "const Outer = struct {\n    holder: Holder,\n};\n\n" ++
        "fn take(holder: Holder) Holder {\n    return holder;\n}\n\nfn build() Holder {\n    ";

    const reported = [_][]const u8{
        "const holder: Holder = .{ .count = 1, .node = .init(null) };\n    return holder;",
        "const holder = Holder{ .node = .init(null) };\n    return holder;",
        "return .{ .node = .init(null) };",
        "return take(.{ .node = .init(null) });",
        "const outer: Outer = .{ .holder = .{ .node = .init(null) } };\n    return outer.holder;",
        "const nodes = [_]Node{ .init(null), .init(&held) };\n    return take(nodes[0]);",
    };

    inline for (reported) |body| {
        var findings = try testing.analyze(@This(), .zig, head ++ body ++ "\n}\n");
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
    }

    const foreign = "const other = @import(\"other.zig\");\n\nconst Holder = struct {\n" ++
        "    node: other.Node,\n};\n\nfn build() Holder {\n" ++
        "    return .{ .node = .init(null) };\n}\n";

    try testing.expect_quiet(@This(), .zig, foreign);
}

test "zig resolves decl literals through this alias as builtin and call parameters" {
    const file_struct = "const Node = @This();\n\nvalue: u32,\nparent: ?u32,\n\n" ++
        "fn init(value: u32, parent: ?u32) Node {\n" ++
        "    return .{ .value = value, .parent = parent };\n}\n\n" ++
        "fn take(node: Node) void {\n    _ = node;\n}\n\n" ++
        "fn run() void {\n    const held = @as(Node, .init(1, null));\n" ++
        "    _ = held;\n    take(.init(1, null));\n}\n";

    try testing.expect_anchors(@This(), .zig, file_struct, &.{
        .{ 15, 37 },
        .{ 17, 19 },
    });
}

test "python super calls and cls constructors report positional None" {
    const firing =
        \\class Mixin:
        \\    def other(self, value):
        \\        return value
        \\
        \\
        \\class Base:
        \\    def __init__(self, name, kind=None):
        \\        self.name = name
        \\        self.kind = kind
        \\
        \\    def work(self, value, extra=None):
        \\        return value, extra
        \\
        \\    @classmethod
        \\    def build(cls, name, kind=None):
        \\        return cls(name, kind)
        \\
        \\
        \\class Child(Mixin, Base):
        \\    def __init__(self, name, kind=None):
        \\        super().__init__(name, None)
        \\
        \\    def work(self, value):
        \\        super().work(value, None)
        \\        super(Child, self).work(value, None)
        \\
        \\    @classmethod
        \\    def make(cls, name):
        \\        super().build(name, None)
        \\        return cls(name, None)
        \\
        \\    def clone(self, name):
        \\        return self.__class__(name, None)
        \\
    ;

    const dataclass_super =
        \\@dataclass
        \\class Base:
        \\    name: str
        \\    kind: str | None = None
        \\
        \\
        \\class Child(Base):
        \\    def __init__(self, name: str):
        \\        super().__init__(name, None)
        \\
        \\
        \\class Derived(Base):
        \\    @classmethod
        \\    def from_name(cls, name: str):
        \\        return cls(name, None)
        \\
    ;

    try testing.expect_anchors(@This(), .python, firing, &.{
        .{ 21, 32 },
        .{ 24, 29 },
        .{ 25, 40 },
        .{ 29, 29 },
        .{ 30, 26 },
        .{ 33, 37 },
    });

    try testing.expect_anchors(@This(), .python, dataclass_super, &.{
        .{ 9, 32 },
        .{ 15, 26 },
    });
}

test "python super and cls stay quiet for keyword args external bases or non-classmethods" {
    const keyword =
        \\class Base:
        \\    def __init__(self, name, kind=None):
        \\        self.name = name
        \\        self.kind = kind
        \\
        \\
        \\class Child(Base):
        \\    def __init__(self, name):
        \\        super().__init__(name, kind=None)
        \\
        \\    @classmethod
        \\    def make(cls, name):
        \\        return cls(name, kind=None)
        \\
    ;

    const external_base =
        \\class Missing(Exception):
        \\    @classmethod
        \\    def make(cls):
        \\        return cls(None)
        \\
        \\
        \\class MissingInit(Exception):
        \\    def __init__(self, value):
        \\        super().__init__(None)
        \\
    ;

    const no_base_init =
        \\class Base:
        \\    pass
        \\
        \\
        \\class Child(Base):
        \\    def __init__(self, name, kind=None):
        \\        super().__init__(name, None)
        \\
    ;

    const positional_only =
        \\class Base:
        \\    def __init__(self, name, kind=None, /):
        \\        self.name = name
        \\        self.kind = kind
        \\
        \\
        \\class Child(Base):
        \\    def __init__(self, name):
        \\        super().__init__(name, None)
        \\
    ;

    const static_and_top =
        \\class Base:
        \\    def __init__(self, name, kind=None):
        \\        self.name = name
        \\        self.kind = kind
        \\
        \\    @staticmethod
        \\    def make(cls, name):
        \\        return cls(name, None)
        \\
        \\
        \\def run(cls, name):
        \\    return cls(name, None)
        \\
    ;

    try testing.expect_quiet(@This(), .python, keyword);
    try testing.expect_quiet(@This(), .python, external_base);
    try testing.expect_quiet(@This(), .python, no_base_init);
    try testing.expect_quiet(@This(), .python, positional_only);
    try testing.expect_quiet(@This(), .python, static_and_top);
}

test "zig callconv functions stay quiet while normal functions with callconv parameters report" {
    const callconv_c = "pub fn divide(a: u64, b: u64, maybe_rem: ?*u64) callconv(.c) u64 {\n" ++
        "    _ = b;\n    _ = maybe_rem;\n    return a;\n}\n\n" ++
        "pub fn run() u64 {\n    return divide(7, 2, null);\n}\n";

    const callconv_void = "pub fn handle(value: ?*u8) callconv(.c) void {\n    _ = value;\n" ++
        "}\n\npub fn run() void {\n    handle(null);\n}\n";

    const callconv_struct_parameter =
        "pub fn entry(a: struct { x: u32 }, b: ?*u8) callconv(.c) " ++
        "void {\n    _ = a;\n    _ = b;\n}\n\n" ++
        "pub fn run() void {\n    entry(.{ .x = 1 }, null);\n}\n";

    const normal_with_callback = "pub fn register(cb: *const fn () callconv(.c) void, " ++
        "extra: ?*u8) void {\n    _ = cb;\n    _ = extra;\n}\n\n" ++
        "pub fn run(cb: *const fn () callconv(.c) void) void {\n    register(cb, null);\n}\n";

    const normal_pub = "pub fn handle(value: ?*u8) void {\n    _ = value;\n}\n\n" ++
        "pub fn run() void {\n    handle(null);\n}\n";

    try testing.expect_quiet(@This(), .zig, callconv_c);
    try testing.expect_quiet(@This(), .zig, callconv_void);
    try testing.expect_quiet(@This(), .zig, callconv_struct_parameter);
    try testing.expect_anchors(@This(), .zig, normal_with_callback, &.{.{ 7, 18 }});
    try testing.expect_anchors(@This(), .zig, normal_pub, &.{.{ 6, 12 }});
}

test "python lambdas bound by assignment report positional None and respect parameter kinds" {
    const module_double = "double = lambda a, b: (a, b)\ndouble(1, None)\n";
    const module_keyword = "double = lambda a, b=None: (a, b)\ndouble(1, b=None)\n";
    const module_single = "single = lambda a: a\nsingle(None)\n";

    const local_lambda = "def run():\n    double = lambda a, b: (a, b)\n" ++
        "    return double(1, None)\n";

    const parenthesized = "double = (lambda a, b: (a, b))\ndouble(1, None)\n";
    const positional_only = "double = lambda a, /, b: (a, b)\ndouble(None, 2)\ndouble(1, None)\n";
    const variadic = "take = lambda a, *rest: (a, rest)\ntake(1, None)\n";
    const kw_only = "take = lambda a, *, b=None: (a, b)\ntake(1, b=None)\n";

    const reassigned = "def run(other):\n    double = lambda a, b: (a, b)\n" ++
        "    double = other\n    return double(1, None)\n";

    try testing.expect_anchors(@This(), .python, module_double, &.{.{ 2, 11 }});
    try testing.expect_quiet(@This(), .python, module_keyword);
    try testing.expect_anchors(@This(), .python, module_single, &.{.{ 2, 8 }});
    try testing.expect_anchors(@This(), .python, local_lambda, &.{.{ 3, 22 }});
    try testing.expect_anchors(@This(), .python, parenthesized, &.{.{ 2, 11 }});
    try testing.expect_anchors(@This(), .python, positional_only, &.{.{ 3, 11 }});
    try testing.expect_quiet(@This(), .python, variadic);
    try testing.expect_quiet(@This(), .python, kw_only);
    try testing.expect_quiet(@This(), .python, reassigned);
}

test "typescript class constructors report through new, super, and new this" {
    const source = "class Scope {\n    constructor(kind: number, parent: Scope | null) {}\n" ++
        "    static empty() {\n        return new this(0, null);\n    }\n}\n\n" ++
        "class Child extends Scope {\n    constructor() {\n        super(1, null);\n    }\n}\n\n" ++
        "function Legacy(kind: number, parent: object | null) {}\n\n" ++
        "new Scope(1, null);\nnew Legacy(1, null);\n";

    const generic = "class Box<T> {\n    constructor(value: T | null) {}\n}\n\n" ++
        "new Box<number>(null);\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 4, 28 },
        .{ 10, 18 },
        .{ 16, 14 },
        .{ 17, 15 },
    });

    try testing.expect_anchors(@This(), .typescript, generic, &.{.{ 5, 17 }});
}

test "typescript bodiless signatures and function-typed bindings stay quiet" {
    const source = "interface Stream {\n    push(chunk: string | null): void;\n" ++
        "    write: (chunk: string | null) => void;\n}\n\n" ++
        "declare function close(target: Stream, reason: string | null): void;\n\n" ++
        "let settle: (value: string | null) => void;\n\n" ++
        "function run(stream: Stream) {\n    stream.push(null);\n    stream.write(null);\n" ++
        "    close(stream, null);\n    settle(null);\n}\n";

    const overloaded = "function open(kind: number): void;\n" ++
        "function open(kind: number, parent: number | null): void;\n" ++
        "function open(kind: number, parent?: number | null) {}\n\nopen(1, null);\n";

    try testing.expect_quiet(@This(), .typescript, source);
    try testing.expect_anchors(@This(), .typescript, overloaded, &.{.{ 5, 9 }});
}

test "typescript call forms and subscript calls resolve to same-file functions and methods" {
    const forms = "function open(kind: number, parent: number | null) {}\n\n" ++
        "class Scope {\n    open(kind: number, parent: number | null) {}\n\n" ++
        "    run() {\n        this.open?.(1, null);\n    }\n}\n\n" ++
        "open<number>(1, null);\nopen?.(1, null);\nopen!(1, null);\n(open)(1, null);\n" ++
        "(function (kind: number, parent: number | null) {})(1, null);\nopen(1, null);\n";

    const subscript = "const onOpen = Symbol('open');\n\nclass Stream {\n" ++
        "    open(kind: number, parent: object | null) {}\n\n" ++
        "    [onOpen](kind: number, parent: object | null) {}\n\n" ++
        "    run() {\n        this.open(1, null);\n        this['open'](1, null);\n" ++
        "        this[`open`](1, null);\n        this[onOpen](1, null);\n    }\n}\n";

    try testing.expect_anchors(@This(), .typescript, forms, &.{
        .{ 7, 24 },
        .{ 11, 17 },
        .{ 12, 11 },
        .{ 13, 10 },
        .{ 14, 11 },
        .{ 15, 56 },
        .{ 16, 9 },
    });

    try testing.expect_anchors(@This(), .typescript, subscript, &.{
        .{ 9, 22 },
        .{ 10, 25 },
        .{ 11, 25 },
        .{ 12, 25 },
    });
}

test "typescript null wrapped in non-null assertion, cast, or parentheses still reports" {
    const source = "function open(kind: number, parent: object) {}\n\n" ++
        "open(1, null!);\nopen(1, null as any);\nopen(1, <any>null);\n" ++
        "open(1, (null));\nopen(1, null);\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 3, 9 },
        .{ 4, 9 },
        .{ 5, 14 },
        .{ 6, 10 },
        .{ 7, 9 },
    });
}

test "javascript getter return call stays quiet" {
    const source = "import { external } from 'x';\n\nclass Accessors {\n" ++
        "    get handler() {\n        return external;\n    }\n\n" ++
        "    run() {\n        this.handler(1, null);\n    }\n}\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "javascript wide calls past thirty two arguments report trailing nulls" {
    const source = "function wide(p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, " ++
        "p13, p14, p15, p16, p17, p18, p19, p20, p21, p22, p23, p24, p25, p26, p27, p28, " ++
        "p29, p30, p31, p32, p33) {}\n\n" ++
        "wide(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, " ++
        "1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, null, null);\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 3, 102 },
        .{ 3, 108 },
    });
}

test "javascript bare calls inside a with body stay quiet and union receivers resolve" {
    const with_source = "function open(kind, parent) {}\n\nfunction run(scope) {\n" ++
        "    with (scope) {\n        open(1, null);\n    }\n}\n\n" ++
        "run({ open(kind, parent) {} });\n";

    const receivers = "class Base {\n    open(kind: number, parent: number | null) {}\n}\n\n" ++
        "class Other {\n    open(kind: number, parent: number | null) {}\n}\n\n" ++
        "type Either = Base | Other;\n\nfunction aliased(value: Either) {\n" ++
        "    value.open(1, null);\n}\n\nfunction constrained<T extends Base>(value: T) {\n" ++
        "    value.open(1, null);\n}\n\nfunction typed(this: Base) {\n" ++
        "    this.open(1, null);\n}\n\nfunction plain(value: Base) {\n" ++
        "    value.open(1, null);\n}\n";

    try testing.expect_quiet(@This(), .javascript, with_source);
    try testing.expect_anchors(@This(), .typescript, receivers, &.{
        .{ 12, 19 },
        .{ 16, 19 },
        .{ 20, 18 },
        .{ 24, 19 },
    });
}

test "javascript methods of exported objects statics and interface bases report" {
    const member =
        \\export const Base = {};
        \\Base.Mixin = {
        \\    run() {
        \\        return this.open(1, null);
        \\    },
        \\    open(kind, parent) {
        \\        return kind;
        \\    },
        \\};
        \\
    ;

    const exported =
        \\export default {
        \\    run() {
        \\        return this.open(1, null);
        \\    },
        \\    open(kind, parent) {
        \\        return kind;
        \\    },
        \\};
        \\
    ;

    const returned =
        \\export function make() {
        \\    return {
        \\        run() {
        \\            return this.open(1, null);
        \\        },
        \\        open(kind, parent) {
        \\            return kind;
        \\        },
        \\    };
        \\}
        \\
    ;

    const static =
        \\export class Factory {
        \\    static create(kind: number, parent: unknown) { return kind; }
        \\    create(kind: number, parent: unknown) { return kind; }
        \\}
        \\Factory.create(1, null);
        \\new Factory().create(1, null);
        \\const f = new Factory();
        \\f.create(2, null);
        \\
    ;

    const commonjs =
        \\exports.parse = function (text, options) {};
        \\module.exports.render = function (tree, options) {};
        \\
        \\exports.parse('a', null);
        \\module.exports.render({}, null);
        \\
    ;

    const chained =
        \\class Base {
        \\    open(kind: number, parent: object | null) {
        \\        return kind;
        \\    }
        \\}
        \\interface Mid extends Base {}
        \\interface Resolved extends Mid {}
        \\export function f(r: Resolved) {
        \\    return r.open(1, null);
        \\}
        \\
    ;

    const extended =
        \\class Base {
        \\    open(kind: number, parent: object | null) {
        \\        return kind;
        \\    }
        \\}
        \\interface Resolved extends Base {
        \\    extra: number;
        \\}
        \\export function f(r: Resolved) {
        \\    return r.open(1, null);
        \\}
        \\
    ;

    const optional = "class Base {\n    open(kind, parent) {}\n    run() {\n" ++
        "        this?.[\"open\"](1, null);\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, member, &.{.{ 4, 29 }});
    try testing.expect_anchors(@This(), .javascript, exported, &.{.{ 3, 29 }});
    try testing.expect_anchors(@This(), .javascript, returned, &.{.{ 4, 33 }});

    try testing.expect_anchors(@This(), .typescript, static, &.{
        .{ 5, 19 },
        .{ 6, 25 },
        .{ 8, 13 },
    });

    try testing.expect_anchors(@This(), .javascript, commonjs, &.{
        .{ 4, 20 },
        .{ 5, 27 },
    });

    try testing.expect_anchors(@This(), .typescript, chained, &.{.{ 9, 22 }});
    try testing.expect_anchors(@This(), .typescript, extended, &.{.{ 10, 22 }});
    try testing.expect_anchors(@This(), .javascript, optional, &.{.{ 4, 27 }});
}

test "javascript rest parameters and arguments after spread stay quiet" {
    const rest = "function invoke(callback, thisArg, ...rest) {\n" ++
        "    return callback.apply(thisArg, rest);\n}\n\nfunction open(kind, parent) {}\n\n" ++
        "invoke(open, globalThis, 1, null, undefined);\ninvoke(null, globalThis, 1, 2);\n" ++
        "open(...[1], null);\nopen(1, null);\n";

    try testing.expect_anchors(@This(), .javascript, rest, &.{
        .{ 8, 8 },
        .{ 10, 9 },
    });
}

test "parenthesized and qualified nulls report across zig, python, go, odin, and rust" {
    const zig_source = "fn open(kind: u32, parent: ?u32) void {\n" ++
        "    _ = kind;\n    _ = parent;\n}\n" ++
        "fn run() void {\n    open(1, (null));\n    open(1, ((null)));\n}\n";

    const py_source = "def scope_open(kind, parent=None):\n    return kind, parent\n\n" ++
        "def run():\n    scope_open(1, (None))\n    scope_open(1, (None,))\n";

    const go_source = "package p\n\nfunc open(kind int, parent *int) {}\n" ++
        "func run() {\n\topen(1, (nil))\n}\n";

    const odin_source = "package p\n\nopen :: proc(kind: int, parent: ^int) {}\n" ++
        "run :: proc() {\n\topen(1, (nil))\n\topen(kind = 1, parent = (nil))\n}\n";

    const rust_source = "fn open(kind: u32, parent: Option<u32>) { let _ = (kind, parent); }\n" ++
        "fn run() {\n    open(1, (None));\n    open(1, None::<u32>);\n" ++
        "    open(1, Option::None);\n    open(1, std::option::Option::None);\n" ++
        "    open(1, core::option::Option::<u32>::None);\n" ++
        "    open(1, MyEnum::None);\n}\n";

    try testing.expect_anchors(@This(), .zig, zig_source, &.{ .{ 6, 14 }, .{ 7, 15 } });
    try testing.expect_anchors(@This(), .python, py_source, &.{.{ 5, 20 }});
    try testing.expect_anchors(@This(), .go, go_source, &.{.{ 5, 11 }});
    try testing.expect_anchors(@This(), .odin, odin_source, &.{.{ 5, 11 }});
    try testing.expect_anchors(@This(), .rust, rust_source, &.{
        .{ 3, 14 },
        .{ 4, 13 },
        .{ 5, 21 },
        .{ 6, 34 },
        .{ 7, 42 },
    });
}

test "javascript and typescript undefined and void literal arguments report by position" {
    const source = "function open(kind: number, parent?: object) { return [kind, parent]; }\n" ++
        "open(1, undefined);\nopen(1, (undefined));\nopen(1, undefined as any);\n" ++
        "open(1, void 0);\nopen(1, (void 0));\nopen(1, void compute());\n" ++
        "function shadowed(undefined: number) { open(1, undefined); }\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 2, 9 },
        .{ 3, 10 },
        .{ 4, 9 },
        .{ 5, 9 },
        .{ 6, 10 },
    });
}

test "TIGER-1258 a chained assignment resolves to the function it assigns" {
    const chained = "var exports = {};\n\nfunction open(kind, parent) {}\n\n" ++
        "var literal = exports.literal = function (kind, parent) {};\nvar first, second;\n" ++
        "first = second = function (kind, parent) {};\nvar alias = exports.alias = open;\n" ++
        "const api = {};\napi.find = api.other = open;\nlet target;\n" ++
        "const wrapped = (target = open);\n\nliteral(1, null);\nfirst(1, null);\n" ++
        "second(1, null);\nalias(1, null);\napi.find(1, null);\napi.other(1, null);\n" ++
        "wrapped(1, null);\n";

    const external = "function run(cb) {\n    let held;\n    let later = held = cb;\n" ++
        "    later(null);\n    let kept = () => {};\n    let other = kept ||= cb;\n" ++
        "    other(null);\n}\n";

    try testing.expect_anchors(@This(), .javascript, chained, &.{
        .{ 14, 12 },
        .{ 15, 10 },
        .{ 16, 11 },
        .{ 17, 10 },
        .{ 18, 13 },
        .{ 19, 14 },
        .{ 20, 12 },
    });

    try testing.expect_quiet(@This(), .javascript, external);
}

test "javascript function aliases resolve while factory and external rewrites stay quiet" {
    const alias = "function open(kind, parent) {}\n\nfunction openTraced(kind, parent) {}\n\n" ++
        "function reconciler(track) {\n    return function reconcile(fiber, child) {};\n}\n\n" ++
        "const debug = false;\nconst alias = open;\n" ++
        "const chosen = debug ? openTraced : open;\nconst api = {};\napi.find = open;\n" ++
        "const reconcile = reconciler(true);\nlet later;\nlater = (kind, parent) => {};\n\n" ++
        "open(1, null);\nalias(1, null);\nchosen(1, null);\napi.find(1, null);\n" ++
        "reconcile(1, null);\nlater(1, null);\n";

    const reassigned_external = "function run(cb) {\n    let resolve = () => {};\n" ++
        "    resolve = cb;\n    resolve(null);\n}\n";

    try testing.expect_anchors(@This(), .javascript, alias, &.{
        .{ 18, 9 },
        .{ 19, 10 },
        .{ 20, 11 },
        .{ 21, 13 },
        .{ 23, 10 },
    });

    try testing.expect_quiet(@This(), .javascript, reassigned_external);
}
