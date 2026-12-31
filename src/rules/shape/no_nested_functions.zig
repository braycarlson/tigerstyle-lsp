const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Category = scylla.View.Category;
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const View = scylla.View;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use only very simple, explicit control flow for clarity.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 1: \"Restrict all code to very simple control flow " ++
                "constructs [...].\"",
        },
    },
    .code = "TS014",
    .default_on = false,
    .description = "A function is declared at the top level rather than inside another " ++
        "function, so the call graph stays flat.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-nested-functions",
    .severity = .warning,
    .summary = "Functions belong at module scope where they can be tested",
    .url = "",
};

const async_word = "async";

const declaring_parents = [_]Category{
    .assignment,
    .branch,
    .declaration,
    .except,
    .loop,
    .match,
    .@"return",
    .@"struct",
    .@"try",
};

const function_any: ?View = null;
const invoking_methods = [_][]const u8{ "apply", "call" };
const module_wrapper_depth_max: u32 = 16;
const parenthesized_depth_max: u32 = 16;
const return_depth_max: u32 = 4;

pub fn run(context: *const Context, sink: *Sink) void {
    if (TestScope.file_is_a_fixture(context)) return;

    var functions = context.views(.function);

    assert(functions.remaining <= context.front.node_count());

    for (0..functions.remaining) |_| {
        const inner = functions.next() orelse break;

        check_nested(context, sink, inner);
    }

    var lambdas = context.views(.lambda);

    assert(lambdas.remaining <= context.front.node_count());

    for (0..lambdas.remaining) |_| {
        const inner = lambdas.next() orelse break;

        check_nested(context, sink, inner);
    }
}

fn check_nested(context: *const Context, sink: *Sink, inner: View) void {
    assert(inner.index() < context.front.node_count());

    const enclosing = inner.enclosing_function() orelse return;
    const held = inner.as_function() orelse return;
    if (held.body() == null) return;

    const name = bound_name_of(context, inner) orelse return;
    const frame = frame_or_extent_of(context, inner) orelse return;

    assert(enclosing.index() < inner.index());
    assert(name < context.front.tokens().len);

    if (exempt(context, .{ .enclosing = enclosing, .function = inner }, frame)) return;

    const anchor = if (inner.category() == .lambda)
        context.front_token(name).span()
    else
        marker_opening(context, frame);

    sink.report(anchor, "the function is declared inside another function");
}

fn bound_name_of(context: *const Context, view: View) ?u32 {
    assert(view.index() < view.node_count());

    if (view.category() != .lambda) {
        const function = view.as_function() orelse return null;
        if (function.name_token()) |named| return named;
        if (view != .javascript) return null;
        if (view.javascript.kind() != .method_definition) return null;
        return js_method_key_token(view);
    }

    const unwrapped = unwrap_bound_expression(view);
    const parent = unwrapped.parent() orelse return null;

    assert(unwrapped.index() <= view.index());
    assert(parent.index() < unwrapped.index());

    if (parent == .javascript) {
        return js_bound_name_of(&.{ .parent = parent, .unwrapped = unwrapped });
    }

    return support.bound_name_of(context, view);
}

fn js_bound_name_of(options: *const struct { parent: View, unwrapped: View }) ?u32 {
    assert(options.parent == .javascript);
    assert(options.parent.index() < options.unwrapped.index());

    switch (options.parent.javascript.kind()) {
        .field_definition, .public_field_definition => {
            const field = options.parent.as_field() orelse return null;
            const value = field.value() orelse return null;
            if (!std.meta.eql(value.span(), options.unwrapped.span())) return null;
            return field.name_token();
        },
        .variable_declarator => {
            const declarator = options.parent.javascript.as_declarator() orelse return null;
            const target = declarator.target() orelse return null;
            const value = declarator.value() orelse return null;
            if (!std.meta.eql(value.span(), options.unwrapped.span())) return null;
            if (target.kind() != .identifier_node) return null;
            return token_first_of(.{ .javascript = target });
        },
        .assignment_expression => {
            var children = options.parent.children();
            const lhs = children.next() orelse return null;
            const rhs = children.next() orelse return null;
            if (!std.meta.eql(rhs.span(), options.unwrapped.span())) return null;
            if (lhs.javascript.kind() != .identifier_node) return null;
            return token_first_of(lhs);
        },
        else => return null,
    }
}

fn js_method_key_token(method: View) ?u32 {
    assert(method == .javascript);
    assert(method.javascript.kind() == .method_definition);

    var children = method.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.javascript.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            .formal_parameters, .statement_block, .type_annotation, .type_parameters => return null,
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

    if (options.parent != .javascript) return false;

    return switch (options.parent.javascript.kind()) {
        .parenthesized_expression => true,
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

fn exempt(
    context: *const Context,
    options: struct { enclosing: View, function: View },
    frame: Frame,
) bool {
    assert(options.enclosing.index() < options.function.index());
    assert(frame.header < context.tokens.len);

    if (!stands_as_a_declaration(context, options.function)) return true;
    if (introduced_by_a_lambda_keyword(context, options.function)) return true;
    if (wraps_a_module(context, options.enclosing)) return true;
    if (nests_a_type(context, options.function)) return true;
    if (names_a_container_member(context, options.function)) return true;

    return closes_over_the_enclosing_function(
        context,
        .{ .enclosing = options.enclosing, .function = options.function },
        frame,
    );
}

fn frame_or_extent_of(context: *const Context, function: View) ?Frame {
    assert(function.span().end() <= context.source.len);

    if (function.category() != .lambda) return Frame.of(context, function);

    const span = function.span();
    const start = context.lexer_index_from(span.offset);
    const limit = context.lexer_index_from(span.end());
    if (limit == 0) return null;

    const end = limit - 1;
    if (end < start) return null;

    assert(start < context.tokens.len);
    assert(end < context.tokens.len);

    return .{ .end = end, .header = start, .start = start };
}

fn introduced_by_a_lambda_keyword(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    if (function == .odin) {
        if (function.category() == .lambda) return true;
    }

    const body = context.tokens_in(function.span());

    assert(body.len <= context.tokens.len);

    for (body) |token| {
        if (token.is_keyword(.other)) continue;

        assert(token.offset >= function.span().offset);

        return token.is_keyword(.lambda);
    }

    return false;
}

fn marker_opening(context: *const Context, frame: Frame) Span {
    assert(frame.header < context.tokens.len);

    const header = context.tokens[frame.header];
    const line_span = context.line_span(context.line_of(header.offset));
    const start = context.lexer_index_from(line_span.offset);
    const limit = @min(frame.header + 1, @as(u32, @intCast(context.tokens.len)));

    assert(start <= limit);

    for (context.tokens[start..limit]) |token| {
        if (token.offset < line_span.offset) continue;
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;

        return token.span();
    }

    return header.span();
}

fn stands_as_a_declaration(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    const unwrapped = unwrap_bound_expression(function);
    const enclosing = unwrapped.parent() orelse return false;
    const header = shape.header_of(context, function);
    const keyworded = if (header) |index| declares_with_keyword(context, index) else false;

    assert(enclosing.index() < unwrapped.index());
    if (header) |index| assert(index < context.tokens.len);

    if (std.mem.findScalar(Category, &declaring_parents, enclosing.category()) != null) return true;

    if (enclosing.category() == .block) {
        const above = enclosing.parent() orelse return true;
        if (above.category() != .@"struct") return true;

        if (function == .javascript) {
            if (function.javascript.kind() == .method_definition) return true;
        }

        return keyworded;
    }

    if (function == .javascript) return false;
    if (enclosing.category() != .expression) return false;
    if (!keyworded) return false;
    return !is_an_argument(function);
}

fn declares_with_keyword(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.is_keyword(.function)) return true;
    if (!token.is_keyword(.other)) return false;
    if (!std.mem.eql(u8, context.text(token), async_word)) return false;

    const next = context.significant_after(index) orelse return false;

    assert(next > index);

    return context.tokens[next].is_keyword(.function);
}

fn is_an_argument(function: View) bool {
    assert(function.as_function() != null);

    const enclosing = function.parent() orelse return false;

    assert(enclosing.index() < function.index());

    if (enclosing.category() != .expression) return false;

    const above = enclosing.parent() orelse return false;

    assert(above.index() < enclosing.index());

    return above.category() == .call;
}

fn wraps_a_module(context: *const Context, enclosing: View) bool {
    assert(enclosing.as_function() != null);

    if (enclosing.enclosing_function() != null) return false;

    var current = enclosing;

    for (0..module_wrapper_depth_max) |_| {
        const parent = current.parent() orelse return false;

        assert(parent.index() < current.index());

        if (parent != .javascript) return false;

        if (parent.category() == .call) {
            if (calls_a_function(context, parent, enclosing)) return true;
        }

        switch (parent.javascript.kind()) {
            .arguments => {
                const call = parent.parent() orelse return false;
                if (call.category() != .call) return false;

                return calls_a_function(context, call, function_any);
            },
            .call_expression, .member_expression, .parenthesized_expression => current = parent,
            else => return false,
        }
    }

    return false;
}

fn calls_a_function(context: *const Context, call: View, wanted: ?View) bool {
    assert(call.category() == .call);
    if (wanted) |held| assert(held.index() > call.index());

    const callee = call.child_first() orelse return false;
    const called = unwrap_invocation(context, callee);

    if (wanted) |held| return called.index() == held.index();
    return called.category() == .function or called.category() == .lambda;
}

fn unwrap_invocation(context: *const Context, callee: View) View {
    assert(callee.index() < callee.node_count());
    assert(callee.span().end() <= context.source.len);

    const current = unwrap_callee_parens(callee);

    if (current != .javascript) return current;

    if (current.javascript.kind() == .member_expression) {
        return method_receiver(context, current, &invoking_methods) orelse current;
    }

    if (current.javascript.kind() == .call_expression) {
        const inner = current.child_first() orelse return current;

        return method_receiver(context, inner, &.{"bind"}) orelse current;
    }

    return current;
}

fn method_receiver(context: *const Context, callee: View, methods: []const []const u8) ?View {
    assert(callee == .javascript);
    assert(methods.len > 0);

    const member = callee.javascript.as_member() orelse return null;
    const object = member.object() orelse return null;
    const property = member.property() orelse return null;
    if (!scan.word_listed(methods, property.text(context.source))) return null;

    return unwrap_callee_parens(.{ .javascript = object });
}

pub fn unwrap_callee_parens(callee: View) View {
    assert(callee.index() < callee.node_count());

    var current = callee;

    for (0..module_wrapper_depth_max) |_| {
        if (current != .javascript) break;
        if (current.javascript.kind() != .parenthesized_expression) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= callee.index());

    return current;
}

fn names_a_container_member(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    if (!context.conventions.types_are_values) return false;

    const parent = function.parent() orelse return false;

    assert(parent.index() < function.index());

    return parent.category() == .@"struct";
}

fn nests_a_type(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    if (!context.conventions.types_are_values) return false;

    var ancestors = function.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return false;

        assert(held.index() < function.index());

        if (held.category() == .function) {
            if (Frame.of(context, held)) |frame| {
                assert(frame.header < context.tokens.len);

                if (support.is_type_level(context, frame)) return true;
            }
        }
    }

    return false;
}

fn closes_over_the_enclosing_function(
    context: *const Context,
    options: struct { enclosing: View, function: View },
    frame: Frame,
) bool {
    assert(options.enclosing.span().end() <= context.source.len);
    assert(options.function.span().end() <= context.source.len);

    if (!context.conventions.nested_functions_can_be_closures) return false;
    if (stands_in_a_return(options.function)) return true;
    if (a_decorator_introduces(context, options.function, frame)) return true;

    assert(options.enclosing.index() < options.function.index());

    return the_enclosing_function_returns(context, options.function, .{
        .enclosing = options.enclosing,
        .frame = frame,
    });
}

fn stands_in_a_return(function: View) bool {
    assert(function.as_function() != null);

    var current = function.parent();

    for (0..return_depth_max) |_| {
        const held = current orelse return false;

        assert(held.index() < function.index());

        if (held.category() == .@"return") return true;
        if (held.category() != .expression) return false;

        current = held.parent();
    }

    return false;
}

fn a_decorator_introduces(context: *const Context, function: View, frame: Frame) bool {
    assert(function.span().end() <= context.source.len);
    assert(frame.header < context.tokens.len);

    if (function != .python) return false;

    const py_function = function.python.as_function() orelse return false;
    var decorators = py_function.decorators();

    return decorators.next() != null;
}

fn the_enclosing_function_returns(
    context: *const Context,
    function: View,
    options: struct { enclosing: View, frame: Frame },
) bool {
    assert(function.span().end() <= context.source.len);
    assert(options.enclosing.index() < function.index());
    assert(options.frame.start < context.tokens.len);

    const named = bound_name_of(context, function) orelse return false;
    const variable = binding_variable_name(function) orelse named;

    for ([_]u32{ named, variable }) |token| {
        const name = context.front_text(token);
        var returns = context.returns_naming(options.enclosing, name);

        for (0..context.tokens.len) |_| {
            const position = returns.next() orelse break;
            if (!options.frame.covers(position)) return true;
        }
    }

    return false;
}

fn binding_variable_name(function: View) ?u32 {
    assert(function.index() < function.node_count());

    if (function != .javascript) return null;

    const unwrapped = unwrap_bound_expression(function);
    const parent = unwrapped.parent() orelse return null;

    assert(parent.index() < unwrapped.index());

    switch (parent.javascript.kind()) {
        .variable_declarator => {
            const declarator = parent.javascript.as_declarator() orelse return null;
            const target = declarator.target() orelse return null;
            if (target.kind() != .identifier_node) return null;
            return token_first_of(.{ .javascript = target });
        },
        .assignment_expression => {
            var children = parent.children();
            const target = children.next() orelse return null;
            const value = children.next() orelse return null;
            if (!std.meta.eql(value.span(), unwrapped.span())) return null;
            if (target.javascript.kind() != .identifier_node) return null;
            return token_first_of(target);
        },
        else => return null,
    }
}

test "a container member is not a nested function" {
    const source = "fn outer() void {\n    const helper = struct {\n        fn make(value: " ++
        "u32) u32 {\n            return value + 1;\n        }\n    };\n\n    _ = " ++
        "helper;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a python nested class method is still nested" {
    const source = "def outer():\n    class Held:\n        def make(self):\n            " ++
        "return 1\n\n    return Held\n";

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a nested function is reported" {
    const source = "def outer():\n    def inner():\n        return 1\n    return inner(1)\n";
    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a returned nested function is quiet" {
    const source = "def outer():\n    def inner():\n        return 1\n    return wrap(inner)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a decorated nested function is quiet" {
    const source = "def outer():\n    @route\n    def inner():\n        return 1\n    call(1)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a nested function under a decorator spanning lines is quiet" {
    const decorated = "def outer(router):\n    @router.post(\n        \"/callback\",\n" ++
        "        name=\"callback\",\n    )\n    def inner(item):\n        return item\n" ++
        "    call(1)\n";

    const called = "def outer(router):\n    register(\n        \"/callback\",\n    )\n" ++
        "    def inner(item):\n        return item\n    call(1)\n";

    try testing.expect_quiet(@This(), .python, decorated);

    var findings = try testing.analyze(@This(), .python, called);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a returned nested function is reported where closures are not a convention" {
    const source = "fn outer() {\n    fn inner() {\n    }\n    return inner;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "an arrow function bound inside a function is nested" {
    const source = "function outer() {\n    const inner = () => 2;\n\n    return inner();\n}\n";
    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a function expression that a return yields is a closure" {
    const yielded = "function handler(element, step) {\n" ++
        "    return function handle(event) {\n        step(element, event);\n    };\n}\n";

    const grouped = "function handler(element, step) {\n" ++
        "    return (function handle(event) {\n        step(element, event);\n    });\n}\n";

    const called = "function handler(element, step) {\n" ++
        "    function handle(event) {\n        step(element, event);\n    }\n\n" ++
        "    return handle(element);\n}\n";

    try testing.expect_quiet(@This(), .javascript, yielded);
    try testing.expect_quiet(@This(), .javascript, grouped);
    try testing.expect_anchors(@This(), .javascript, called, &.{.{ 2, 5 }});
}

test "a returned arrow function is a closure" {
    const source = "function outer() {\n    const inner = () => 2;\n\n    return inner;\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a function expression bound inside a function is left to the lambda rule" {
    const source = "function outer() {\n    const inner = function () {};\n\n    return " ++
        "inner();\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a nested function named only inside an argument or a sibling is reported" {
    const keyword = "def g(items):\n    def key(item):\n        return item.name\n\n" ++
        "    return sorted(items, key=key)\n";

    const sibling = "def outer():\n    def first():\n        return 1\n\n" ++
        "    def second():\n        return first\n\n    return second()\n";

    try testing.expect_anchors(@This(), .python, keyword, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .python, sibling, &.{ .{ 2, 5 }, .{ 5, 5 } });
}

test "a nested function returned whole, in a tuple, or wrapped is a closure" {
    const source = "def outer(f):\n    def a():\n        return 1\n\n    def b():\n" ++
        "        return 2\n\n    def c():\n        return 3\n\n    if f:\n" ++
        "        return a, b\n\n    return update_wrapper(c, f)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python async method of a nested class is still nested" {
    const source = "def outer():\n    class Held:\n        async def load(self):\n" ++
        "            return 1\n\n    return Held\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 3, 9 }});
}

test "a closure returned in a parenthesised tuple, list, or multiline tuple is quiet" {
    const paren = "def outer():\n    def inner():\n        return 1\n\n" ++
        "    return (inner, 2)\n";

    const list = "def outer():\n    def inner():\n        return 1\n\n" ++
        "    return [inner, 2]\n";

    const wrapped = "def outer():\n    def inner():\n        return 1\n\n" ++
        "    return (\n        2,\n        inner,\n    )\n";

    const called = "def outer():\n    def inner():\n        return 1\n\n" ++
        "    return inner() + 2\n";

    const paren_called = "def outer():\n    def inner():\n        return 1\n\n" ++
        "    return (inner(), 2)\n";

    try testing.expect_quiet(@This(), .python, paren);
    try testing.expect_quiet(@This(), .python, list);
    try testing.expect_quiet(@This(), .python, wrapped);
    try testing.expect_anchors(@This(), .python, called, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .python, paren_called, &.{.{ 2, 5 }});
}

test "a comment on or after a multiline python decorator keeps the function quiet" {
    const trailing = "def outer(router):\n    @router.post(\n        \"/callback\",\n" ++
        "        name=\"callback\",\n    )  # note\n    def inner(item):\n" ++
        "        return item\n    call(1)\n";

    const between = "def outer(router):\n    @router.post(\n        \"/callback\",\n" ++
        "    )  # note\n    # still the decorator\n    async def inner(item):\n" ++
        "        return item\n    call(1)\n";

    const chained = "def outer(router):\n    @router(\n        \"a\",\n    ).post(\n" ++
        "        \"/callback\",\n    )  # note\n    def inner(item):\n" ++
        "        return item\n    call(1)\n";

    const called = "def outer(router):\n    register(\n        \"/callback\",\n" ++
        "    )  # note\n    def inner(item):\n        return item\n    call(1)\n";

    const undecorated = "@route\ndef outer():\n    def inner():\n        return 1\n" ++
        "    return inner()\n";

    try testing.expect_quiet(@This(), .python, trailing);
    try testing.expect_quiet(@This(), .python, between);
    try testing.expect_quiet(@This(), .python, chained);
    try testing.expect_anchors(@This(), .python, called, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, undecorated, &.{.{ 3, 5 }});
}

test "javascript class methods and fields inside a function are nested" {
    const methods = "function outer() {\n    class K {\n        constructor() {}\n" ++
        "        m() {}\n        get v() { return 1; }\n    }\n    new K().m();\n}\n";

    const fields = "function outer(key: string) {\n    class K {\n" ++
        "        static [key] = () => 1;\n        @dec\n        f = () => 2;\n    }\n" ++
        "    return new K();\n}\n";

    try testing.expect_anchors(@This(), .javascript, methods, &.{
        .{ 3, 9 },
        .{ 4, 9 },
        .{ 5, 9 },
    });

    var field_findings = try testing.analyze(@This(), .typescript, fields);
    defer field_findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), field_findings.count());
}

test "only a module-level iife or umd wrapper is exempt" {
    const inner_and_tostring = "function outer() {\n    (function () {\n" ++
        "        function inner() {}\n        inner();\n    })();\n}\n" ++
        "const source = (function () {\n    function helper() {}\n" ++
        "    helper();\n}).toString();\n";

    const module_iife = "(function () {\n    function helper() {}\n    helper();\n})();\n";

    const module_umd = "(function (root, factory) {\n    factory();\n})(this, function () {\n" ++
        "    function helper() {}\n    helper();\n});\n";

    try testing.expect_anchors(@This(), .javascript, inner_and_tostring, &.{
        .{ 3, 9 },
        .{ 8, 5 },
    });

    try testing.expect_quiet(@This(), .javascript, module_iife);
    try testing.expect_quiet(@This(), .javascript, module_umd);
}

test "javascript return without semicolon and non-call return values are handled accurately" {
    const asi = "function b() {\n  return cleanup\n  function cleanup() {}\n}\n";

    const non_direct = "function a(signal) {\n    const handler = () => {};\n" ++
        "    signal.on(handler);\n    return () => signal.off(handler);\n}\n" ++
        "function b(c) {\n    function render() {}\n" ++
        "    return c ? run(render) : walk(render);\n}\n" ++
        "function d(x) {\n    function f() {}\n    return x || run(f);\n}\n";

    try testing.expect_quiet(@This(), .javascript, asi);

    try testing.expect_anchors(@This(), .javascript, non_direct, &.{
        .{ 7, 5 },
        .{ 11, 5 },
        .{ 2, 11 },
    });
}

test "typescript overloads with object parameter types, parens, named expressions, and anchors" {
    const overload = "function outer() {\n    function make(p: {a: string}): void;\n" ++
        "    function make(p: any) {}\n    make({ a: \"\" });\n}\n";

    const paren = "function outer() {\n    const f = ((x) => x);\n" ++
        "    const g = (x) => x;\n    return f(g(1));\n}\n";

    const named_expression = "function outer() {\n    const f = function g() {};\n" ++
        "    const obj = { sort: function sort(fn) { return fn; } };\n" ++
        "    const list = [function item() {}];\n    return [f(), obj, list];\n}\n";

    const anchor = "function outer(e) {\n    if (e) { function inner() {} }\n    return 1;\n}\n";

    const comment_anchor = "function outer() {\n    /* multi\n    line */ function inner() {}\n" ++
        "    return 1;\n}\n";

    try testing.expect_anchors(@This(), .typescript, overload, &.{.{ 3, 5 }});
    try testing.expect_anchors(@This(), .javascript, paren, &.{ .{ 2, 11 }, .{ 3, 11 } });
    try testing.expect_anchors(@This(), .javascript, named_expression, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .javascript, anchor, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .javascript, comment_anchor, &.{.{ 3, 13 }});
}

test "an odin procedure literal bound by := is left to the lambda rule while :: reports" {
    const literal = "package p\n\nouter :: proc() {\n\tstep := proc(v: int) -> int {\n" ++
        "\t\treturn v\n\t}\n\t_ = step(1)\n}\n";

    const typed = "package p\n\nouter :: proc() {\n" ++
        "\theld: proc(int) -> int = proc(v: int) -> int {\n\t\treturn v\n\t}\n" ++
        "\t_ = held(1)\n}\n";

    const named = "package p\n\nouter :: proc() {\n\tstep :: proc(v: int) -> int {\n" ++
        "\t\treturn v\n\t}\n\t_ = step(1)\n}\n";

    try testing.expect_quiet(@This(), .odin, literal);
    try testing.expect_quiet(@This(), .odin, typed);
    try testing.expect_anchors(@This(), .odin, named, &.{.{ 4, 2 }});
}

test "an odin procedure literal behind a directive is left to the lambda rule" {
    const source =
        \\package p
        \\
        \\import "core:fmt"
        \\
        \\outer :: proc() {
        \\    inlined := #force_inline proc(v: int) -> int {
        \\        return v
        \\    }
        \\
        \\    named :: #force_inline proc(v: int) -> int {
        \\        return v
        \\    }
        \\
        \\    fmt.println(inlined(1), named(1))
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 10, 5 }});
}

test {
    _ = @import("no_nested_functions_test.zig");
}
