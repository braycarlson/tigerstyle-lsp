const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const value_targets = @import("../value_targets.zig");
const Context = @import("../context.zig");
const Function = scylla.View.Function;
const Parameter = scylla.View.Parameter;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const View = scylla.View;
const parameter_count_max = scylla.limits.parameter_count_max;

const Signature = struct {
    count: u32,
    parameters: Span,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Good function shape is often the inverse of an hourglass: a few " ++
                "parameters, a simple return type, and a lot of meaty logic between the braces.\"",
        },
    },
    .code = "TS003",
    .default_on = true,
    .description = "A function takes at most `parameters_max` parameters; past that the " ++
        "arguments are easy to mix up and belong in an options struct.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "too-many-parameters",
    .severity = .warning,
    .summary = "A signature must not exceed `parameters_max` parameters",
    .url = "",
};

const class_method_decorator = "@classmethod";

const implicit_class_methods = [_][]const u8{
    "__class_getitem__",
    "__init_subclass__",
    "__new__",
    "__prepare__",
};

const parenthesized_depth_max: u32 = 16;
const variadic_marker = "...";

pub fn run(context: *const Context, sink: *Sink) void {
    var functions = context.views(.function);

    assert(functions.remaining <= context.front.node_count());

    for (0..functions.remaining) |_| {
        const node = functions.next() orelse break;

        if (is_function_expression(node)) {
            if (bound_name_of(context, node) == null) {
                if (!is_default_export_function(node)) continue;
            }
        }

        check_callable(context, sink, node);
    }

    var lambdas = context.views(.lambda);

    assert(lambdas.remaining <= context.front.node_count());

    for (0..lambdas.remaining) |_| {
        const node = lambdas.next() orelse break;

        if (bound_name_of(context, node) == null) {
            if (!is_default_export_function(node)) continue;
        }

        check_callable(context, sink, node);
    }

    switch (context.front.language) {
        .go => report_wide_interface_methods(context, sink),
        .zig => report_wide_prototypes(context, sink),
        .css, .javascript, .markup, .odin, .python, .rust, .typescript => {},
    }
}

fn check_callable(context: *const Context, sink: *Sink, node: View) void {
    assert(node.index() < context.front.node_count());

    const function = node.as_function() orelse return;
    const parameters = function.parameters_span() orelse return;
    const count = parameter_count(context, function);

    assert(count <= parameter_count_max);

    report_wide(context, sink, .{ .count = count, .parameters = parameters });
}

fn report_wide_interface_methods(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .go);

    var nodes = context.views(.@"struct");

    for (0..nodes.remaining) |_| {
        const node = nodes.next() orelse return;

        assert(node.category() == .@"struct");

        if (!is_an_interface(node)) continue;

        const methods = node.child_first_of(.parameters) orelse continue;
        var fields = methods.children_of(.declaration);

        for (0..fields.remaining) |_| {
            const field = fields.next() orelse break;
            const list = method_parameters(field) orelse continue;
            const parameters = parenthesised_span(context, list) orelse continue;
            const count = field_parameter_count(list);

            report_wide(context, sink, .{ .count = count, .parameters = parameters });
        }
    }
}

fn report_wide_prototypes(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .zig);

    var nodes = context.views(.parameters);

    for (0..nodes.remaining) |_| {
        const node = nodes.next() orelse return;

        assert(node.category() == .parameters);

        if (!shape.is_a_prototype(node)) continue;

        const parameters = parenthesised_span(context, node) orelse continue;
        const count = parameter_count(context, .{ .view = node });

        report_wide(context, sink, .{ .count = count, .parameters = parameters });
    }
}

fn report_wide(context: *const Context, sink: *Sink, signature: Signature) void {
    const allowed = context.settings.thresholds.parameters_max;

    assert(signature.count <= parameter_count_max);
    assert(signature.parameters.end() <= context.source.len);

    if (signature.count <= allowed) return;

    sink.report_formatted(
        signature.parameters,
        "the function takes {d} parameters, over the {d} the style allows",
        .{ signature.count, allowed },
    );
}

fn is_an_interface(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .go => |held| held.kind() == .interface_type,
        .javascript, .odin, .python, .rust, .zig => false,
    };
}

fn is_a_function_type(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .go => |held| held.kind() == .func_type,
        .javascript, .odin, .python, .rust, .zig => false,
    };
}

fn method_parameters(field: View) ?View {
    assert(field.category() == .declaration);

    const member = field.as_field() orelse return null;
    if (member.name_token() == null) return null;

    const signature = member.type_of() orelse return null;
    if (!is_a_function_type(signature)) return null;

    assert(signature.index() > field.index());

    return signature.child_first_of(.parameters);
}

fn field_parameter_count(list: View) u32 {
    assert(list.category() == .parameters);

    var fields = list.children_of(.declaration);
    var count: u32 = 0;

    for (0..fields.remaining) |_| {
        const field = fields.next() orelse break;
        const names = @max(name_count(field), 1);

        count = @min(count +| names, parameter_count_max);
    }

    assert(count <= parameter_count_max);

    return count;
}

fn name_count(field: View) u32 {
    assert(field.category() == .declaration);

    const member = field.as_field() orelse return 0;
    const type_of = member.type_of() orelse return 0;
    var children = field.children();
    var count: u32 = 0;

    assert(type_of.index() > field.index());

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.index() >= type_of.index()) break;

        count += 1;
    }

    assert(count < type_of.index() - field.index());

    return count;
}

fn parenthesised_span(context: *const Context, holder: View) ?Span {
    assert(holder.category() == .parameters);

    var positions = holder.positions();
    var offset: ?u32 = null;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse return null;
        const token = context.front_token(position);

        if (offset) |open| {
            assert(open < token.offset);

            if (token.is_punctuation(.paren_close)) {
                return .{ .length = token.end() - open, .offset = open };
            }
        } else {
            if (token.is_punctuation(.paren_open)) offset = token.offset;
        }
    }

    return null;
}

fn parameter_count(context: *const Context, function: Function) u32 {
    assert(function.view.span().end() <= context.source.len);

    var parameters = function.parameters();
    var count: u32 = 0;
    const bound = passes_a_receiver(context, function);

    for (0..parameters.remaining) |index| {
        const parameter = parameters.next() orelse break;
        if (std.mem.eql(u8, context.span_text(parameter.span), variadic_marker)) continue;

        const ts_this = index == 0 and support.is_typescript_this_parameter(parameter);

        const receiver = ts_this or (bound and index == 0 and is_implicit_receiver(
            context,
            function,
            parameter,
        ));

        if (!receiver) count += 1;
    }

    assert(count <= parameter_count_max);
    assert(count <= function.parameters().count());

    return count;
}

fn is_implicit_receiver(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (names_a_receiver(context, parameter)) return true;
    return python_positional_receiver(context, function, parameter);
}

fn python_positional_receiver(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.index() < context.front.node_count());
    assert(parameter.span.end() <= context.source.len);

    if (function.view != .python) return false;

    const defined = function.view.python.as_function() orelse return false;
    const argument = parameter.node.python.as_argument() orelse return false;

    switch (defined.parameter_class(&argument)) {
        .positional, .positional_only => {},
        .keyword, .keyword_rest, .positional_rest => return false,
    }

    if (python_is_implicit_class_method(context, function)) return true;
    if (has_decorator(context, function.view, class_method_decorator)) return true;
    return is_class_member(function.view);
}

fn python_is_implicit_class_method(context: *const Context, function: Function) bool {
    assert(function.view == .python);

    const token = function.name_token() orelse return false;
    const name = context.front_text(token);

    assert(name.len > 0);

    return scan.word_in(&implicit_class_methods, name);
}

fn has_decorator(context: *const Context, function: View, wanted: []const u8) bool {
    assert(function.span().end() <= context.source.len);
    assert(wanted.len > 0);

    var decorators = function.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        const text = scan.trim_ascii(decorator.text(context.source));
        if (std.mem.eql(u8, text, wanted)) return true;
    }

    return false;
}

fn is_class_member(function: View) bool {
    assert(function.index() < function.node_count());
    assert(function.category() == .function);

    var ancestors = function.ancestors();

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse return false;

        switch (ancestor.category()) {
            .@"struct" => return true,
            .function, .lambda => return false,
            else => {},
        }
    }

    return false;
}

fn is_function_expression(node: View) bool {
    assert(node.index() < node.node_count());

    const expression = switch (node) {
        .javascript => |held| held.kind() == .function_expression or
            held.kind() == .generator_function,
        .go, .odin, .python, .rust, .zig => false,
    };

    if (expression) assert(node.category() == .function);

    return expression;
}

fn is_default_export_function(node: View) bool {
    assert(node.index() < node.node_count());

    if (node != .javascript) return false;

    switch (node.javascript.kind()) {
        .arrow_function,
        .function_expression,
        .generator_function,
        => {},
        else => return false,
    }

    const unwrapped = unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return false;

    assert(parent.index() < unwrapped.index());

    return parent.javascript.kind() == .export_statement;
}

fn bound_name_of(context: *const Context, view: View) ?u32 {
    assert(view.index() < view.node_count());

    if (view.category() != .lambda) {
        if (!is_function_expression(view)) {
            const function = view.as_function() orelse return null;

            return function.name_token();
        }
    }

    const unwrapped = unwrap_bound_expression(view);
    const parent = unwrapped.parent() orelse return null;
    const offset = unwrapped.span().offset;

    assert(unwrapped.index() <= view.index());
    assert(parent.index() < unwrapped.index());

    return switch (parent.category()) {
        .declaration => declared_name_of(&.{ .parent = parent, .view = unwrapped }, offset),
        .assignment => assigned_name_of(
            context,
            &.{ .parent = parent, .view = unwrapped },
            offset,
        ),
        .expression => keyed_name_of(.{ .parent = parent, .view = unwrapped }),
        .parameter => parameter_default_name_of(&.{ .parent = parent, .view = unwrapped }),
        else => null,
    };
}

fn unwrap_bound_expression(view: View) View {
    assert(view.index() < view.node_count());

    var current = view;

    for (0..parenthesized_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (!is_transparent_wrapper(&.{ .child = current, .parent = parent })) break;

        current = parent;
    }

    assert(current.index() <= view.index());

    return current;
}

fn is_transparent_wrapper(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.parent.index() < options.parent.node_count());

    if (is_parenthesized(options.parent)) return true;
    if (options.parent != .javascript) return false;

    return switch (options.parent.javascript.kind()) {
        .as_expression, .non_null_expression, .satisfies_expression => same_first_child(&.{
            .child = options.child,
            .parent = options.parent,
        }),
        .type_assertion => same_last_child(&.{ .child = options.child, .parent = options.parent }),
        else => false,
    };
}

fn same_first_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());

    const first = options.parent.child_first() orelse return false;

    assert(first.index() > options.parent.index());

    return first.index() == options.child.index();
}

fn same_last_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());

    const last = options.parent.children().last() orelse return false;

    assert(last.index() > options.parent.index());

    return last.index() == options.child.index();
}

fn is_parenthesized(view: View) bool {
    assert(view.index() < view.node_count());

    const grouped = switch (view) {
        .go => |held| held.kind() == .paren_expr,
        .javascript => |held| held.kind() == .parenthesized_expression,
        .odin => |held| held.kind() == .parenthesized_expression,
        .python => |held| held.kind() == .parenthesized,
        .rust => |held| held.kind() == .expr_paren or held.kind() == .expr_group,
        .zig => |held| held.kind() == .grouped_expression,
    };

    if (grouped) assert(view.category() == .expression);

    return grouped;
}

fn declared_name_of(options: *const struct { parent: View, view: View }, offset: u32) ?u32 {
    assert(offset <= options.parent.span().end());
    assert(options.parent.category() == .declaration);
    assert(options.parent.span().offset <= options.view.span().offset);

    if (options.parent == .javascript) {
        if (options.parent.as_field()) |field| {
            const value = field.value() orelse return null;
            if (!std.meta.eql(value.span(), options.view.span())) return null;
            return field.name_token();
        }
    }

    if (options.parent.as_declaration()) |declaration| {
        var names = declaration.names();
        if (names.next()) |position| return position;
    }

    return name_before(options.parent, offset);
}

fn assigned_name_of(
    context: *const Context,
    options: *const struct { parent: View, view: View },
    offset: u32,
) ?u32 {
    assert(options.parent.category() == .assignment);
    assert(offset <= options.parent.span().end());
    assert(options.parent.span().offset <= options.view.span().offset);

    if (updates_in_place(options.parent)) return null;

    if (value_targets.holds_a_list(options.parent)) {
        return value_targets.variable_of(
            context,
            &.{ .parent = options.parent, .value = options.view },
        );
    }

    if (options.parent == .javascript) {
        const kind = options.parent.javascript.kind();

        switch (kind) {
            .assignment_expression, .augmented_assignment_expression => {},
            else => return null,
        }

        var children = options.parent.children();
        const target = children.next() orelse return null;
        const value = children.next() orelse return null;

        assert(target.index() < value.index());

        if (!std.meta.eql(value.span(), options.view.span())) return null;
        return token_first_of(target);
    }

    return name_before(options.parent, offset);
}

fn keyed_name_of(options: struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .expression);
    assert(options.parent.index() < options.view.index());

    if (options.parent == .python) return null;

    var children = options.parent.children();
    const key = children.next() orelse return null;
    const value = children.next() orelse return null;

    assert(key.index() < value.index());

    if (!std.meta.eql(value.span(), options.view.span())) return null;

    if (options.parent == .javascript) {
        return switch (options.parent.javascript.kind()) {
            .assignment_pattern, .pair => token_first_of(key),
            else => null,
        };
    }

    if (key.category() != .name) return null;
    if (!is_keyed(&.{ .key = key, .value = value })) return null;

    var positions = key.positions();

    return positions.next();
}

fn parameter_default_name_of(options: *const struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .parameter);
    assert(options.parent.index() < options.view.index());

    if (options.parent != .javascript) return null;

    const kind = options.parent.javascript.kind();

    if (kind != .required_parameter) {
        if (kind != .optional_parameter) return null;
    }

    const equal = options.parent.javascript.token_first(.equal) orelse return null;
    if (options.view.token_start() <= equal) return null;

    var children = options.parent.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.javascript.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            else => return token_first_of(child),
        }
    }

    return null;
}

fn token_first_of(view: View) ?u32 {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    for (view.token_start()..view.token_end()) |position| {
        const index: u32 = @intCast(position);
        if (view.token_at(index).kind != .comment) return index;
    }

    return null;
}

fn updates_in_place(assignment: View) bool {
    assert(assignment.category() == .assignment);
    assert(assignment.index() < assignment.node_count());

    return switch (assignment) {
        .javascript => |held| held.kind() == .augmented_assignment_expression and
            !held.holds(.question_question_equal) and
            !held.holds(.bar_bar_equal) and
            !held.holds(.ampersand_ampersand_equal),
        .python => |held| held.kind() == .aug_assign,
        else => false,
    };
}

fn is_keyed(options: *const struct { key: View, value: View }) bool {
    assert(options.key.category() == .name);
    assert(options.key.token_end() <= options.value.token_start());

    for (options.key.token_end()..options.value.token_start()) |position| {
        const token = options.key.token_at(@intCast(position));
        if (token.is_punctuation(.assign)) return true;
        if (token.is_punctuation(.colon)) return true;
    }

    return false;
}

fn name_before(parent: View, offset: u32) ?u32 {
    assert(parent.index() < parent.node_count());

    var names = parent.children_of(.name);

    for (0..names.remaining) |_| {
        const name = names.next() orelse return null;

        assert(name.category() == .name);
        assert(name.index() > parent.index());

        if (name.span().end() > offset) continue;

        var positions = name.positions();

        return positions.next();
    }

    return null;
}

fn passes_a_receiver(context: *const Context, function: Function) bool {
    assert(function.view.index() < context.front.node_count());

    if (context.conventions.receiver_names.len == 0) return false;

    assert(function.view.as_function() != null);

    return !support.is_static_method(context, function.view);
}

fn names_a_receiver(context: *const Context, parameter: Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    const name = parameter.name orelse return false;
    const text = context.front_text(name);

    assert(text.len <= parameter.span.length);

    for (context.conventions.receiver_names) |receiver| {
        assert(receiver.len > 0);

        if (std.mem.eql(u8, receiver, text)) return true;
    }

    return false;
}

fn expect_list(options: *const struct { list: []const u8, source: []const u8 }) !void {
    assert(options.source.len > options.list.len);
    assert(options.list.len > 0);

    var findings = try testing.analyze(@This(), .zig, options.source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "8 parameters") != null);
    try std.testing.expectEqualStrings(options.list, findings.span(0).text(options.source));
}

test "parameters are counted without the receiver" {
    const source = "def wide(self, a, b, c, d, e, f, g, h):\n    return 1\n";
    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "8 parameters") != null);
}

test "a static method counts its first parameter whatever its name" {
    const source = "class Shape:\n    @staticmethod\n" ++
        "    def wide(self, a, b, c, d, e, f, g):\n        return a\n\n" ++
        "    def bound(self, a, b, c, d, e, f, g):\n        return a\n";

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "8 parameters") != null);
    try std.testing.expect(findings.span(0).offset < std.mem.find(u8, source, "def bound").?);
}

test "a python generic and a bound lambda count their parameters" {
    const generic = "def gen8[T](a, b, c, d, e, f, g, h):\n    return a\n";
    const lambda = "wide = lambda a, b, c, d, e, f, g, h: a\n";
    var generic_findings = try testing.analyze(@This(), .python, generic);
    defer generic_findings.deinit();

    var lambda_findings = try testing.analyze(@This(), .python, lambda);
    defer lambda_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), generic_findings.count());
    try std.testing.expect(std.mem.find(u8, generic_findings.message(0), "8 parameters") != null);
    try std.testing.expectEqual(@as(u32, 1), lambda_findings.count());

    const span = lambda_findings.span(0);

    try std.testing.expectEqualStrings("a, b, c, d, e, f, g, h", lambda[span.offset..span.end()]);
}

test "a zig parameter named self is counted like any other" {
    const source = "fn wide(self: *IO, a: u32, b: u32, c: u32, d: u32, e: u32, f: u32, " ++
        "g: u32) void {\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "8 parameters") != null);
}

test "a rust parameter named self is the receiver" {
    const source = "fn wide(self, a: u32, b: u32, c: u32, d: u32, e: u32, f: u32, g: u32) {\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an unbalanced parameter list is counted without crashing" {
    try testing.expect_quiet(@This(), .rust, "fn narrow(first: Vec<u32>], second: u32) {\n}\n");
}

test "a generic parameter list is counted once" {
    const source = "fn narrow(first: Vec<(u32, u32)>, second: u32) {\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a wide arrow function bound to a name is reported" {
    const source = "const wide = (a, b, c, d, e, f, g, h) => a;\n";
    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "8 parameters") != null);
}

test "unbound javascript function expressions match arrows and stay quiet while bound ones report" {
    const passed_fn = "run(function (a, b, c, d, e, f, g, h) {\n    return a;\n});\n";
    const passed_arrow = "run((a, b, c, d, e, f, g, h) => a);\n";
    const returned_fn = "function make() {\n    return function (a, b, c, d, e, f, g, h) {\n" ++
        "        return a;\n    };\n}\n";

    const returned_arrow = "function make() {\n    return (a, b, c, d, e, f, g, h) => a;\n}\n";
    const iife_fn = "(function (a, b, c, d, e, f, g, h) { return a; })(1,2,3,4,5,6,7,8);\n";
    const iife_arrow = "((a, b, c, d, e, f, g, h) => a)(1,2,3,4,5,6,7,8);\n";
    const bound_fn = "const wide = function (a, b, c, d, e, f, g, h) { return a; };\n";
    const default_fn = "export default function (a, b, c, d, e, f, g, h) { return a; }\n";
    const default_arrow = "export default (a, b, c, d, e, f, g, h) => a;\n";

    try testing.expect_quiet(@This(), .javascript, passed_fn);
    try testing.expect_quiet(@This(), .javascript, passed_arrow);
    try testing.expect_quiet(@This(), .javascript, returned_fn);
    try testing.expect_quiet(@This(), .javascript, returned_arrow);
    try testing.expect_quiet(@This(), .javascript, iife_fn);
    try testing.expect_quiet(@This(), .javascript, iife_arrow);

    for ([_][]const u8{ bound_fn, default_fn, default_arrow }) |source| {
        var findings = try testing.analyze(@This(), .javascript, source);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
    }
}

test "a wide go func literal bound to a name is reported" {
    const source = "package main\n\nvar wide = func(a, b, c, d, e, f, g, h int) int {\n\t" ++
        "return a\n}\n";

    var findings = try testing.analyze(@This(), .go, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a zig prototype without a body counts its parameters" {
    const wide = "(a: u8, b: u8, c: u8, d: u8, e: u8, f: u8, g: u8, h: u8)";
    const unnamed = "(u8, u8, u8, u8, u8, u8, u8, u8)";
    const file = "extern fn wide" ++ wide ++ " callconv(.c) void;\n";
    const member = "const A = struct {\n    pub extern \"c\" fn wide" ++ unnamed ++ " void;\n};\n";

    try expect_list(&.{ .list = wide, .source = file });
    try expect_list(&.{ .list = unnamed, .source = member });
}

test "a zig function type is not a declaration" {
    const list = "(u8, u8, u8, u8, u8, u8, u8, u8)";
    const alias = "const Run = fn " ++ list ++ " void;\n";
    const field = "const A = struct {\n    run: *const fn " ++ list ++ " void,\n};\n";
    const parameter = "extern fn narrow(run: *const fn " ++ list ++ " void) void;\n";

    try testing.expect_quiet(@This(), .zig, alias);
    try testing.expect_quiet(@This(), .zig, field);
    try testing.expect_quiet(@This(), .zig, parameter);
}

test "the zig variadic marker is not a parameter" {
    const list = "a: u8, b: u8, c: u8, d: u8, e: u8, f: u8, g: u8, ...";
    const line = "extern fn print(" ++ list ++ ") void;\n";
    const trailing = "extern fn print(" ++ list ++ ",) void;\n";
    const defined = "fn print(" ++ list ++ ",) callconv(.c) void {\n}\n";

    try testing.expect_quiet(@This(), .zig, line);
    try testing.expect_quiet(@This(), .zig, trailing);
    try testing.expect_quiet(@This(), .zig, defined);
}

test "a go interface method counts its parameters" {
    const wide = "(a, b, c, d, e, f, g, h int)";
    const unnamed = "(int, string, bool, byte, rune, int8, int16, int32)";
    const spread = "(a, b, c, d, e, f, g int, rest ...int)";
    const nested = "(callback func(x, y int), a, b, c, d, e, f, g int)";

    const source = "package shapes\n\nimport \"fmt\"\n\ntype Shape interface {\n" ++
        "\tfmt.Stringer\n" ++
        "\tarea" ++ wide ++ " (int, error)\n" ++
        "\tnarrow(a int) int\n" ++
        "\tunnamed" ++ unnamed ++ " error\n" ++
        "\tspread" ++ spread ++ "\n" ++
        "\tnested" ++ nested ++ "\n" ++
        "}\n";

    var findings = try testing.analyze(@This(), .go, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 4), findings.count());
    try std.testing.expectEqualStrings(wide, findings.span(0).text(source));
    try std.testing.expectEqualStrings(unnamed, findings.span(1).text(source));
    try std.testing.expectEqualStrings(spread, findings.span(2).text(source));
    try std.testing.expectEqualStrings(nested, findings.span(3).text(source));
    try std.testing.expect(std.mem.find(u8, findings.message(3), "8 parameters") != null);
}

test "a go function type is not a declaration" {
    const list = "(a, b, c, d, e, f, g, h int)";
    const alias = "package shapes\n\ntype Run func" ++ list ++ "\n";
    const field = "package shapes\n\ntype Holder struct {\n\tcallback func" ++ list ++ "\n}\n";
    const term = "package shapes\n\ntype Term interface {\n\tfunc" ++ list ++ "\n}\n";

    try testing.expect_quiet(@This(), .go, alias);
    try testing.expect_quiet(@This(), .go, field);
    try testing.expect_quiet(@This(), .go, term);
}

test "a python implicit receiver is skipped whatever its name" {
    const method_new = "def __new__(mcs, name, bases, namespace, a, b, c, d):\n    return a\n";

    const class_method = "class Builder:\n" ++
        "    @classmethod\n" ++
        "    def make(klass, a, b, c, d, e, f, g):\n" ++
        "        return a\n\n" ++
        "    def update(this, a, b, c, d, e, f, g):\n" ++
        "        return a\n";

    const wide_meta = "class Meta(type):\n" ++
        "    def __new__(mcls, name, bases, namespace, a, b, c, d, e):\n" ++
        "        return a\n";

    const keyword_only = "class Holder:\n" ++
        "    def work(*, a, b, c, d, e, f, g, h):\n" ++
        "        return a\n";

    const nested = "class Outer:\n" ++
        "    def run(self):\n" ++
        "        def inner(this, a, b, c, d, e, f, g):\n" ++
        "            return a\n" ++
        "        return inner\n";

    try testing.expect_quiet(@This(), .python, method_new);
    try testing.expect_quiet(@This(), .python, class_method);

    var wide_findings = try testing.analyze(@This(), .python, wide_meta);
    defer wide_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), wide_findings.count());
    try std.testing.expect(std.mem.find(u8, wide_findings.message(0), "8 parameters") != null);

    var keyword_findings = try testing.analyze(@This(), .python, keyword_only);
    defer keyword_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), keyword_findings.count());
    try std.testing.expect(std.mem.find(u8, keyword_findings.message(0), "8 parameters") != null);

    var nested_findings = try testing.analyze(@This(), .python, nested);
    defer nested_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), nested_findings.count());
    try std.testing.expect(std.mem.find(u8, nested_findings.message(0), "8 parameters") != null);
}

test "a python dictionary value or keyword argument is not a bound lambda" {
    const dictionary_entry = "table = {handler: lambda a, b, c, d, e, f, g, h: a}\n";
    const keyword_argument = "register(handler=lambda a, b, c, d, e, f, g, h: a)\n";
    const grouped = "handler = (lambda a, b, c, d, e, f, g, h: a)\n";

    try testing.expect_quiet(@This(), .python, dictionary_entry);
    try testing.expect_quiet(@This(), .python, keyword_argument);

    var findings = try testing.analyze(@This(), .python, grouped);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "8 parameters") != null);
}

test "a typescript this parameter is an implicit receiver and does not count" {
    const seven = "function f(this: Window, a: number, b: number, c: number, d: number, " ++
        "e: number, f: number, g: number) {}\n";

    const eight = "function f(this: Window, a: number, b: number, c: number, d: number, " ++
        "e: number, f: number, g: number, h: number) {}\n";

    const defaulted = "function f(a = this, b = 1, c = 2, d = 3, e = 4, f = 5, g = 6, h = 7) {}\n";

    try testing.expect_quiet(@This(), .typescript, seven);

    var eight_findings = try testing.analyze(@This(), .typescript, eight);
    defer eight_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), eight_findings.count());
    try std.testing.expect(std.mem.find(u8, eight_findings.message(0), "8 parameters") != null);

    var default_findings = try testing.analyze(@This(), .typescript, defaulted);
    defer default_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), default_findings.count());
    try std.testing.expect(std.mem.find(u8, default_findings.message(0), "8 parameters") != null);
}

test "a wide javascript arrow assigned to a member, index, key, or default reports" {
    const source = "obj.f = (a, b, c, d, e, f, g, h) => a;\n" ++
        "arr[k] = (a, b, c, d, e, f, g, h) => a;\n" ++
        "const o = { 's': (a, b, c, d, e, f, g, h) => a, [k]: (a, b, c, d, e, f, g, h) => a };\n" ++
        "function wrap(fn = (a: number, b: number, c: number, d: number, e: number, f: number, " ++
        "g: number, h: number) => a) { return fn; }\n";

    var findings = try testing.analyze(@This(), .typescript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 5), findings.count());
}

test "TIGER-1345 a wide literal that a go or odin list stores in a member has no name" {
    const go = "package p\n\nfunc f() {\n    held.run, kept[0], named = " ++
        "func(a, b, c, d, e, f, g, h, i int) {}, " ++
        "func(a, b, c, d, e, f, g, h, i int) {}, " ++
        "func(a, b, c, d, e, f, g, h, i int) {}\n}\n";

    const odin = "package p\n\nf :: proc() {\n    held.run, kept[0], named = " ++
        "proc(a, b, c, d, e, f, g, h, i: int) {}, " ++
        "proc(a, b, c, d, e, f, g, h, i: int) {}, " ++
        "proc(a, b, c, d, e, f, g, h, i: int) {}\n}\n";

    try testing.expect_anchors(@This(), .go, go, &.{.{ 4, 116 }});
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 4, 118 }});
}

test "TIGER-1345 a wide literal behind another value of its list is bound to a name" {
    const go = "package p\n\nvar first, second = func() {}, " ++
        "func(a, b, c, d, e, f, g, h, i int) {}\n";

    const odin = "package p\n\nfirst, second := proc() {}, " ++
        "proc(a, b, c, d, e, f, g, h, i: int) {}\n";

    try testing.expect_anchors(@This(), .go, go, &.{.{ 3, 36 }});
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 3, 33 }});
}

test {
    _ = @import("too_many_parameters_test.zig");
}
