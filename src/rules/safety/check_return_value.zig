const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const python_importers = @import("../python_importers.zig");
const python_iterators = @import("../python_iterators.zig");
const python_modules = @import("../python_modules.zig");
const python_origins = @import("../python_origins.zig");
const rust_return_values = @import("rust_return_values.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const CallsFunction = scylla.Calls.Function;
const Context = @import("../context.zig");
const DiscardReads = @import("../discard_reads.zig");
const Imports = @import("../../linter.zig").Imports;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const PythonSemantic = scylla.python.Semantic;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const View = scylla.View;

const Callee = struct {
    method: []const u8,
    name: []const u8,
    spelled: View,
};

const Discard = enum { none, unfixed, value };

const DottedPath = struct {
    head: Token,
    tail: []const u8,
};

const JsArrowCall = struct {
    awaited: bool,
    call: JsView,
};

const JsCallArgs = struct {
    count: u32,
    has_spread: bool,
};

const JsCallee = struct {
    has_receiver: bool,
    method: []const u8,
    name: []const u8,
    qualified: ?[]const u8,
    spelled: JsView,
};

const JsParamRange = struct {
    max: u32,
    min: u32,
};

const OverloadTally = struct {
    all_count: u32 = 0,
    all_value: bool = true,
    matched_all_value: bool = true,
    matched_count: u32 = 0,

    fn record(
        tally: *OverloadTally,
        context: *const Context,
        signature: JsView,
        arguments: JsCallArgs,
        awaited: bool,
    ) void {
        assert(is_script(context.front.language));
        assert(signature.index() < signature.node_count());

        const returns_value = ts_signature_is_value(context, signature, awaited);

        tally.all_count += 1;
        if (!returns_value) tally.all_value = false;

        if (js_arguments_match_signature(context, arguments, signature)) {
            tally.matched_count += 1;
            if (!returns_value) tally.matched_all_value = false;
        }
    }

    fn result(tally: *const OverloadTally) ?bool {
        assert(tally.matched_count <= tally.all_count);

        if (tally.all_count == 0) return null;
        if (tally.all_value) return true;
        if (tally.matched_count == 0) return false;
        return tally.matched_all_value;
    }
};

const Ownership = enum { any, owned };

const TsAliases = struct {
    arguments: [ts_type_parameters_max]JsView = undefined,
    count: u32 = 0,
    expansions: u32 = 0,
    parameters: [ts_type_parameters_max]u32 = undefined,

    fn target_of(aliases: *TsAliases, context: *const Context, spelled: JsView) ?JsView {
        assert(aliases.count <= aliases.parameters.len);
        assert(spelled.span().end() <= context.source.len);

        const is_generic = spelled.kind() == .generic_type;
        const head = if (is_generic) spelled.child_first() orelse return null else spelled;
        if (head.kind() != .type_identifier) return null;
        if (aliases.expansions == alias_depth_max) return null;

        const bound = binding_index_at(context, head.span()) orelse return null;
        const node = context.front.bindings().at(bound).node;
        if (node >= context.front.node_count()) return null;

        aliases.expansions += 1;

        const declaring = context.view(node).declaring_of().javascript;

        if (declaring.kind() == .type_parameter) return aliases.argument_of(declaring.index());
        if (declaring.kind() != .type_alias_declaration) return null;

        if (is_generic) aliases.bind(&.{ .alias = declaring, .spelled = spelled });

        const target = declaring.children().last() orelse return null;
        const name = declaring.child_first() orelse return null;
        if (target.index() == name.index()) return null;

        return target;
    }

    fn argument_of(aliases: *const TsAliases, parameter: u32) ?JsView {
        assert(aliases.count <= aliases.parameters.len);
        assert(aliases.expansions <= alias_depth_max);

        for (aliases.parameters[0..aliases.count], 0..) |held, index| {
            if (held == parameter) return aliases.arguments[index];
        }

        return null;
    }

    fn bind(aliases: *TsAliases, options: *const struct { alias: JsView, spelled: JsView }) void {
        assert(options.alias.kind() == .type_alias_declaration);
        assert(options.spelled.kind() == .generic_type);

        const parameters = options.alias.child_first_of(.type_parameters) orelse return;
        const arguments = options.spelled.child_first_of(.type_arguments) orelse return;
        var names = parameters.children_of(.type_parameter);
        var types = arguments.children();

        for (0..ts_type_parameters_max) |_| {
            const name = names.next() orelse return;
            const argument = types.next() orelse return;
            if (aliases.count == aliases.parameters.len) return;

            aliases.parameters[aliases.count] = name.index();
            aliases.arguments[aliases.count] = argument;
            aliases.count += 1;
        }
    }
};

const Statement = struct {
    fixable: bool,
    node: View,
};

const PythonAncestor = struct { is_listed: bool, name: []const u8 };

const PythonLineage = struct {
    count: u32,
    items: [python_response_base_max]PythonAncestor,

    const empty: PythonLineage = .{ .count = 0, .items = undefined };

    fn push(lineage: *PythonLineage, ancestor: *const PythonAncestor) void {
        assert(lineage.count <= python_response_base_max);
        assert(ancestor.name.len > 0);

        if (lineage.count == python_response_base_max) return;

        for (lineage.items[0..lineage.count]) |held| {
            if (std.mem.eql(u8, held.name, ancestor.name)) return;
        }

        lineage.items[lineage.count] = ancestor.*;
        lineage.count += 1;
    }
};

const alias_depth_max: u32 = 8;
const await_word = "await";
const block_steps_max: u32 = 128;
const discard_blank = "_, ";
const discard_blanks = "_, _, _, _, _, _, _, ";
const fixture_walk_max: u32 = 16;
const group_depth_max: u32 = 8;
const import_path_max: u32 = 256;
const itself_names = [_][]const u8{ "Self", "cls", "self", "this" };
const path_buffer_max: u32 = 4_096;
const python_builtins_prefix = "builtins.";

const python_extra_value_names = [_][]const u8{
    "copy.copy",
    "io.open",
    "ntpath.join",
    "ntpath.split",
    "os.open",
    "os.path.split",
    "os.read",
    "os.wait",
    "os.write",
    "posixpath.join",
    "posixpath.split",
    "re.split",
    "shlex.join",
    "shlex.split",
};

const fixture_directories = [_][]const u8{
    ".snapshots",
    "__snapshots__",
    "fixture",
    "fixtures",
    "snapshots",
    "testdata",
};

const js_assertion_globals = [_][]const u8{ "assert", "expect" };

const js_assertion_modules = [_][]const u8{
    "assert",
    "assert/strict",
    "chai",
    "node:assert",
    "node:assert/strict",
};

const js_promise_types = [_][]const u8{ "Promise", "PromiseLike" };
const js_then_method = "then";
const js_void_callable_names = [_][]const u8{"VoidFunction"};
const js_void_methods = [_][]const u8{"forEach"};
const js_void_nullable_types = [_][]const u8{ "null", "undefined", "void" };
const js_void_types = [_][]const u8{ "never", "undefined", "void" };
const python_lazy_value_names = [_][]const u8{
    "aiter",
    "enumerate",
    "filter",
    "iter",
    "map",
    "reversed",
    "zip",
};

const python_package_files = [_][]const u8{ "__init__.py", "conftest.py" };
const receiver_steps_max: u32 = 16;
const ts_type_parameters_max: u32 = 8;
const ts_type_work_max: u32 = 32;

const python_raises_methods = [_][]const u8{
    "assertRaises",
    "assertRaisesMessage",
    "assertRaisesRegex",
    "assertRaisesRegexp",
};

const python_raises_origins = [_][]const u8{
    "numpy.testing.assert_raises",
    "numpy.testing.assert_raises_regex",
    "py.test.raises",
    "pytest.RaisesExc",
    "pytest.RaisesGroup",
    "pytest.raises",
    "raises",
};

const python_test_roots = [_][]const u8{ "__tests__", "spec", "test", "tests" };

const python_value_methods_niladic = [_][]const u8{
    "capitalize",
    "casefold",
    "isdigit",
    "isnumeric",
    "items",
    "keys",
    "lower",
    "popitem",
    "swapcase",
    "title",
    "upper",
    "values",
};

const python_void_return_types = [_][]const u8{
    "Never",
    "NoReturn",
    "None",
    "typing.Never",
    "typing.NoReturn",
    "typing_extensions.Never",
    "typing_extensions.NoReturn",
};

const python_response_base_max: u32 = 16;

const python_void_write_types = [_][]const u8{
    "FakePayload",
    "FileResponse",
    "HttpResponse",
    "HttpResponseBadRequest",
    "HttpResponseBase",
    "HttpResponseForbidden",
    "HttpResponseGone",
    "HttpResponseNotAllowed",
    "HttpResponseNotFound",
    "HttpResponseNotModified",
    "HttpResponsePermanentRedirect",
    "HttpResponseRedirect",
    "HttpResponseRedirectBase",
    "HttpResponseServerError",
    "JsonResponse",
    "OutputWrapper",
    "SimpleTemplateResponse",
    "TemplateResponse",
};

const type_of_builtin = "@TypeOf";
const value_count_max: u32 = 8;

const zig_concrete_prefixes = [_][]const u8{
    "?",
    "@This",
    "@Vector",
    "enum",
    "error",
    "extern",
    "fn",
    "opaque",
    "packed",
    "struct",
    "union",
};

const zig_primitive_types = [_][]const u8{
    "anyerror",
    "anyframe",
    "anyopaque",
    "bool",
    "c_char",
    "c_int",
    "c_long",
    "c_longdouble",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
    "comptime_float",
    "comptime_int",
    "f128",
    "f16",
    "f32",
    "f64",
    "f80",
    "isize",
    "type",
    "usize",
};

pub const rule: Rule = .{
    .citations = &.{
        .{ .standard = "TigerStyle", .text = "\"All errors must be handled.\"" },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 7: \"The return value of non-void functions must be checked " ++
                "by each calling function [...].\"",
        },
    },
    .code = "TS017",
    .default_on = false,
    .description = "A returned value is used, because a call made only for its effect hides the " ++
        "result it also produced.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .stable,
    .name = "check-return-value",
    .severity = .warning,
    .summary = "Use a return value or discard it explicitly",
    .url = "",
};

pub fn run(context: *const Context, sink: *Sink) void {
    if (file_is_a_fixture(context)) return;

    if (is_script(context.front.language)) {
        javascript_run(context, sink);

        return;
    }

    if (context.front.language == .rust) {
        rust_return_values.run(context, sink);

        return;
    }

    for (context.front.nodes_of(.call)) |position| {
        const call = context.view(position);
        const inner = call.span();
        const spelled = call.child_first() orelse continue;

        assert(call.category() == .call);

        if (spelled.span().offset != inner.offset) continue;

        const awaited = awaited_by(context, call) != null;
        const statement = statement_of(context, call) orelse continue;
        const written = callee_text(context, .{ .call = call, .spelled = spelled }) orelse continue;
        if (written.len == 0) continue;

        const name = safety.resolved(context, written);
        const callee: Callee = .{ .method = leaf_of(name), .name = name, .spelled = spelled };

        assert(callee.method.len <= name.len);

        const discard = discards_a_value(context, call, &callee, awaited);
        if (discard == .none) continue;

        const fixable_value = discard == .value and statement.fixable;
        const values: u32 = if (fixable_value)
            value_count(context, call, name)
        else
            0;

        report(context, sink, statement.node, name, values);
    }
}

fn file_is_a_fixture(context: *const Context) bool {
    assert(context.path.len <= std.math.maxInt(u32));

    const path = if (context.settings.project_path.len > 0)
        context.settings.project_path
    else
        context.path;

    assert(path.len <= std.math.maxInt(u32));

    if (path_holds_segment(path, &fixture_directories)) return true;
    if (!TestScope.file_is_a_fixture(context)) return false;
    if (context.front.language != .python) return true;

    const base = scylla.path.file_name(path);
    if (scan.word_in(&python_package_files, base)) return false;

    if (python_has_package_marker(context)) return false;
    return !python_is_imported(context);
}

fn python_is_imported(context: *const Context) bool {
    assert(context.front.language == .python);
    assert(context.path.len <= std.math.maxInt(u32));

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;
    if (context.front.nodes_of(.call).len == 0) return false;

    const located = decoded_path(imports, context.path) orelse return false;
    var buffer: [python_modules.path_bytes_max]u8 = undefined;
    const path = python_modules.path_absolute(imports.io, located, &buffer) orelse return false;

    return python_importers.is_imported(imports, &.{ .path = path, .roots = &python_test_roots });
}

fn is_script(language: Language) bool {
    const script = language == .javascript or language == .typescript;

    if (language == .javascript) assert(script);
    if (language == .python) assert(!script);

    return script;
}

fn javascript_run(context: *const Context, sink: *Sink) void {
    assert(is_script(context.front.language));

    for (context.front.nodes_of(.call)) |position| {
        const call = context.view(position);

        assert(call == .javascript);
        assert(call.category() == .call);

        const statement = javascript_statement_of(context, call) orelse continue;
        const awaited = javascript_call_awaited(call.javascript);

        if (call.javascript.kind() == .new_expression) {
            javascript_new_report(context, sink, .{
                .awaited = awaited,
                .call = call,
                .statement = statement,
            });

            continue;
        }

        if (javascript_iife_report_name(context, call.javascript, awaited)) |iife_name| {
            report(context, sink, statement, iife_name, 1);

            continue;
        }

        const callee = javascript_callee_of(context, call) orelse continue;
        if (!javascript_discards_a_value(context, call, &callee, awaited)) continue;

        report(context, sink, statement, callee.name, 1);
    }
}

fn javascript_iife_report_name(
    context: *const Context,
    js_call: JsView,
    awaited: bool,
) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(js_call.kind() == .call_expression);

    const call = js_call.as_call() orelse return null;
    const callee = javascript_unwrap_expression(call.callee() orelse return null);

    switch (callee.kind()) {
        .arrow_function, .function_expression, .generator_function => {},
        else => return null,
    }

    const function = callee.as_function() orelse return null;
    const returns_promise = !awaited and function.is_async();

    if (!returns_promise) {
        const returns_generator = callee.kind() == .generator_function;
        if (!returns_generator) return null;
    }

    if (function.name_token()) |token| {
        const name = callee.token_at(token).text(context.source);
        if (name.len > 0) return name;
    }

    return "the call";
}

fn javascript_statement_of(context: *const Context, call: View) ?View {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    const js_call = call.javascript;
    const direct_parent = js_call.parent() orelse return null;
    const held = if (direct_parent.kind() == .await_expression) direct_parent else js_call;
    var current = held;
    var nested = false;

    for (0..group_depth_max * 2) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .expression_statement => {
                const first = parent.child_first() orelse return null;
                if (first.index() != current.index()) return null;
                return context.view(if (nested) held.index() else parent.index());
            },
            .parenthesized_expression => current = parent,
            .sequence_expression => {
                current = parent;
                nested = true;
            },
            .ternary_expression => {
                const condition = parent.child_first() orelse return null;
                if (condition.index() == current.index()) return null;

                current = parent;
                nested = true;
            },
            .binary_expression => {
                if (!javascript_is_logical_binary(parent)) return null;

                const first = parent.child_first() orelse return null;
                const last = parent.children().last() orelse return null;
                if (first.index() == last.index()) return null;
                if (last.index() != current.index()) return null;

                current = parent;
                nested = true;
            },
            else => return null,
        }
    }

    return null;
}

fn javascript_is_logical_binary(node: JsView) bool {
    assert(node.kind() == .binary_expression);
    assert(node.index() < node.node_count());

    if (node.holds(.ampersand_ampersand)) return true;
    if (node.holds(.bar_bar)) return true;
    return node.holds(.question_question);
}

fn javascript_call_awaited(js_call: JsView) bool {
    assert(js_call.index() < js_call.node_count());

    const parent = js_call.parent() orelse return false;
    return parent.kind() == .await_expression;
}

fn javascript_new_report(
    context: *const Context,
    sink: *Sink,
    options: struct { awaited: bool, call: View, statement: View },
) void {
    assert(is_script(context.front.language));
    assert(options.call.javascript.kind() == .new_expression);

    const call = options.call.javascript.as_call() orelse return;
    const callee = call.callee() orelse return;
    const name = javascript_constructor_name(context, callee) orelse return;
    if (name.len == 0) return;

    if (options.awaited) {
        if (std.mem.eql(u8, name, "Promise")) {
            const arguments = options.call.javascript.child_first_of(.type_arguments) orelse return;
            const type_first = arguments.child_first() orelse return;
            if (!ts_type_node_is_value(context, type_first, false)) return;
        }
    }

    report(context, sink, options.statement, name, 1);
}

fn javascript_constructor_name(context: *const Context, callee: JsView) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(callee.index() < context.front.node_count());

    if (callee.kind() == .identifier_node) return callee.text(context.source);
    if (callee.kind() != .member_expression) return null;

    const member = callee.as_member() orelse return null;
    const property = member.property() orelse return null;
    if (!javascript_is_property_name(property)) return null;
    if (javascript_is_identifier_chain(callee)) return callee.text(context.source);
    return property.text(context.source);
}

fn javascript_callee_of(context: *const Context, call: View) ?JsCallee {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    const js_call = call.javascript.as_call() orelse return null;
    const callee = js_call.callee() orelse return null;

    if (callee.kind() == .identifier_node) {
        const text = callee.text(context.source);
        if (text.len == 0) return null;

        return .{
            .has_receiver = false,
            .method = text,
            .name = text,
            .qualified = null,
            .spelled = callee,
        };
    }

    if (callee.kind() != .member_expression) return null;

    const member = callee.as_member() orelse return null;
    const property = member.property() orelse return null;
    if (!javascript_is_property_name(property)) return null;

    const method = property.text(context.source);
    if (method.len == 0) return null;

    const qualified = if (javascript_is_identifier_chain(callee))
        callee.text(context.source)
    else
        null;

    const name = if (qualified) |held|
        held
    else if (javascript_is_this_member(callee))
        callee.text(context.source)
    else
        method;

    return .{
        .has_receiver = true,
        .method = method,
        .name = name,
        .qualified = qualified,
        .spelled = callee,
    };
}

fn javascript_is_property_name(node: JsView) bool {
    assert(node.index() < node.node_count());

    return switch (node.kind()) {
        .identifier_node, .private_property_identifier, .property_identifier => true,
        else => false,
    };
}

fn javascript_is_identifier_chain(root: JsView) bool {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..safety.call_head_max) |_| {
        if (current.kind() == .identifier_node) return true;
        if (current.kind() != .member_expression) return false;
        if (current.child_first_of(.optional_chain) != null) return false;

        const member = current.as_member() orelse return false;
        const property = member.property() orelse return false;
        if (!javascript_is_property_name(property)) return false;

        current = member.object() orelse return false;
    }

    return false;
}

fn javascript_is_this_member(root: JsView) bool {
    assert(root.index() < root.node_count());

    if (root.kind() != .member_expression) return false;
    if (root.child_first_of(.optional_chain) != null) return false;

    const member = root.as_member() orelse return false;
    const object = member.object() orelse return false;
    return object.kind() == .this;
}

fn javascript_discards_a_value(
    context: *const Context,
    call: View,
    callee: *const JsCallee,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    if (!callee.has_receiver) {
        return javascript_bare_discards_a_value(context, call, callee, awaited);
    }

    if (javascript_owned_value(context, call, callee.method, awaited)) |value| return value;

    const conventions = context.conventions;

    if (callee.qualified) |qualified| {
        if (scan.word_listed(conventions.call_void_names, qualified)) return false;
        if (scan.word_listed(conventions.call_value_names, qualified)) return true;
    }

    if (scan.word_listed(conventions.call_void_methods, callee.method)) return false;
    if (scan.word_in(&js_void_methods, callee.method)) return false;

    if (!awaited) {
        if (std.mem.eql(u8, callee.method, js_then_method)) {
            if (javascript_has_single_argument(call.javascript)) return true;
        }
    }

    if (scan.word_listed(conventions.call_value_methods, callee.method)) {
        return !javascript_receiver_asserts(context, callee.spelled);
    }

    if (javascript_receiver_is_call_result(callee.spelled)) {
        return javascript_agreed_free_function_value(context, call, callee.method, awaited);
    }

    return false;
}

fn javascript_receiver_asserts(context: *const Context, spelled: JsView) bool {
    assert(is_script(context.front.language));
    assert(spelled.kind() == .member_expression);

    var current = spelled;

    for (0..receiver_steps_max) |_| {
        current = javascript_unwrap_expression(current);

        switch (current.kind()) {
            .call_expression => {
                if (javascript_requires_an_assertion_module(context, current)) return true;

                current = current.child_first() orelse return false;
            },
            .identifier_node => {
                const bound = binding_index_at(context, current.span()) orelse {
                    return scan.word_listed(&js_assertion_globals, current.text(context.source));
                };

                if (javascript_imported_module(context, bound)) |module| {
                    return scan.word_listed(&js_assertion_modules, module);
                }

                current = javascript_initializer_of(context, bound) orelse return false;
            },
            .member_expression => current = current.child_first() orelse return false,
            else => return false,
        }
    }

    return false;
}

fn javascript_requires_an_assertion_module(context: *const Context, call: JsView) bool {
    assert(call.kind() == .call_expression);
    assert(call.span().end() <= context.source.len);

    const held = call.as_call() orelse return false;
    const callee = held.callee() orelse return false;
    if (!std.mem.eql(u8, callee.text(context.source), "require")) return false;

    var arguments = held.arguments();
    const first = arguments.next() orelse return false;
    if (first.kind() != .string_node) return false;

    const written = first.text(context.source);
    if (written.len < 2) return false;

    return scan.word_listed(&js_assertion_modules, written[1 .. written.len - 1]);
}

fn javascript_imported_module(context: *const Context, bound: u32) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    if (context.front.bindings().at(bound).class != .import) return null;

    var facts = context.facts_of(bound);
    const fact = facts.next() orelse return null;

    return context.span_text(fact.specifier);
}

fn javascript_initializer_of(context: *const Context, bound: u32) ?JsView {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    const binding = context.front.bindings().at(bound);
    if (binding.class == .parameter) return null;
    if (binding.node >= context.front.node_count()) return null;

    var current = context.view(binding.node).javascript;

    for (0..receiver_steps_max) |_| {
        if (current.kind() == .variable_declarator) {
            const declarator = current.as_declarator() orelse return null;

            return declarator.value();
        }

        current = current.parent() orelse return null;
    }

    return null;
}

fn javascript_is_free_function(function: JsView) bool {
    assert(function.index() < function.node_count());

    var current = function;

    switch (function.kind()) {
        .arrow_function, .function_expression, .generator_function => {},
        .function_declaration, .generator_function_declaration => return true,
        else => return false,
    }

    for (0..group_depth_max) |_| {
        const parent = current.parent() orelse return false;

        assert(parent.index() < current.index());

        switch (parent.kind()) {
            .as_expression, .parenthesized_expression, .satisfies_expression => current = parent,
            .assignment_expression => {
                const target = parent.child_first() orelse return false;

                return target.kind() == .identifier_node;
            },
            .variable_declarator => return true,
            else => return false,
        }
    }

    return false;
}

fn javascript_block_holds(options: *const struct { call: JsView, declared: JsView }) bool {
    assert(options.call.kind() == .call_expression);
    assert(options.declared.node_count() == options.call.node_count());

    const span = options.call.span();
    var current = options.declared;

    for (0..block_steps_max) |_| {
        current = current.parent() orelse return true;
        if (current.kind() != .statement_block) continue;

        const block = current.span();
        return block.offset <= span.offset and span.end() <= block.end();
    }

    return false;
}

fn javascript_has_single_argument(js_call: JsView) bool {
    assert(js_call.kind() == .call_expression);
    assert(js_call.index() < js_call.node_count());

    const call = js_call.as_call() orelse return false;
    var arguments = call.arguments();
    const first = arguments.next() orelse return false;
    if (first.kind() == .spread_element) return false;
    return arguments.next() == null;
}

fn javascript_receiver_is_call_result(spelled: JsView) bool {
    assert(spelled.kind() == .member_expression);
    assert(spelled.index() < spelled.node_count());

    const member = spelled.as_member() orelse return false;
    const object = javascript_unwrap_expression(member.object() orelse return false);

    return switch (object.kind()) {
        .call_expression, .new_expression => true,
        else => false,
    };
}

fn javascript_agreed_free_function_value(
    context: *const Context,
    call: View,
    name: []const u8,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(name.len > 0);
    assert(call.category() == .call);

    var held: ?bool = null;

    for (context.tables.rows_named(name)) |row| {
        const function = &context.tables.functions()[row];

        if (function.container != null) continue;
        if (function.overload) continue;
        if (!std.mem.eql(u8, function.name.text(context.source), name)) continue;

        const declared = context.view(function.node).javascript;
        if (!javascript_is_free_function(declared)) continue;
        if (!javascript_block_holds(&.{ .call = call.javascript, .declared = declared })) continue;

        const value = javascript_function_value_for_call(context, function, call, awaited);

        if (held) |seen| {
            if (seen != value) return false;
        }

        held = value;
    }

    return held orelse false;
}

fn javascript_owned_value(
    context: *const Context,
    call: View,
    method: []const u8,
    awaited: bool,
) ?bool {
    assert(is_script(context.front.language));
    assert(call.category() == .call);
    assert(method.len <= context.source.len);

    const held = call.as_call() orelse return null;
    const receiver = held.receiver() orelse return null;

    if (javascript_receiver_is_this(receiver)) {
        if (ts_enclosing_class_field_is_void(context, call.javascript, method, awaited)) {
            return false;
        }
    }

    const owner = context.tables.receiver_type_of(&.{
        .node = call,
        .receiver = receiver,
    }) orelse return null;

    if (ts_owner_field_is_void_callable(context, &.{ .method = method, .owner = owner }, awaited)) {
        return false;
    }

    if (context.tables.method_of(&.{ .held = owner, .name = method })) |function| {
        return javascript_function_value_for_call(context, function, call, awaited);
    }

    const is_static = std.mem.eql(u8, context.span_text(receiver.span()), owner);

    if (ts_owner_method_overloads_value(context, &.{
        .awaited = awaited,
        .call = call,
        .is_static = is_static,
        .method = method,
        .owner = owner,
    })) |value| {
        return value;
    }

    if (member_value(context, &.{ .method = method, .owner = owner })) |value| return value;
    if (context.tables.function_of(method) == null) return null;

    const itself = scan.word_in(&itself_names, context.span_text(receiver.span()));

    if (!itself) {
        if (!declares_a_type(context, owner)) return null;
    }

    const agreed = agreed_value(context, method, .owned, awaited) orelse return null;
    return agreed != .none;
}

fn javascript_receiver_is_this(receiver: View) bool {
    assert(receiver == .javascript);
    assert(receiver.index() < receiver.node_count());

    return javascript_unwrap_expression(receiver.javascript).kind() == .this;
}

fn javascript_bare_discards_a_value(
    context: *const Context,
    call: View,
    callee: *const JsCallee,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(!callee.has_receiver);

    if (binding_index_at(context, callee.spelled.span())) |bound| {
        const bindings = context.front.bindings();
        const binding = bindings.at(bound);

        switch (binding.class) {
            .constant, .function, .local, .method => {},
            .field, .import, .other, .parameter, .type, .variant => return false,
        }

        if (ts_binding_is_void_callable(context, bound, awaited)) return false;

        if (javascript_function_for_binding(context, bound)) |function| {
            return javascript_function_value_for_call(context, function, call, awaited);
        }

        return javascript_signature_for_binding(context, bound, call, awaited);
    }

    const conventions = context.conventions;

    if (scan.word_listed(conventions.call_void_names, callee.name)) return false;
    return scan.word_listed(conventions.call_value_names, callee.name);
}

fn javascript_function_value_for_call(
    context: *const Context,
    function: *const CallsFunction,
    call: View,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(function.node < context.front.node_count());

    const fn_view = context.view(function.node).javascript;
    const name = function.name.text(context.source);

    if (javascript_overloads_value(context, &.{
        .anchor = fn_view,
        .awaited = awaited,
        .call = call,
        .name = name,
    })) |value| {
        return value;
    }

    return javascript_callee_returns_a_value(context, function, awaited);
}

fn javascript_function_for_binding(context: *const Context, bound: u32) ?*const CallsFunction {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    const rows = context.tables.rows_bound(bound);
    if (rows.first < rows.end) return &context.tables.functions()[rows.first];

    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return null;

    const declaring = context.view(binding.node).declaring_of().javascript;
    const target_node = javascript_declared_function_node(declaring) orelse {
        if (declaring.kind() == .function_signature) {
            return javascript_overload_implementation(context, bound);
        }

        return null;
    };

    return context.tables.function_at(target_node.index());
}

fn javascript_declared_function_node(declaring: JsView) ?JsView {
    assert(declaring.index() < declaring.node_count());

    switch (declaring.kind()) {
        .arrow_function,
        .function_declaration,
        .function_expression,
        .generator_function,
        .generator_function_declaration,
        => return declaring,
        .variable_declarator => {
            const declarator = declaring.as_declarator() orelse return null;
            const raw = declarator.value() orelse return null;
            const value = javascript_unwrap_expression(raw);

            return switch (value.kind()) {
                .arrow_function, .function_expression, .generator_function => value,
                else => null,
            };
        },
        else => return null,
    }
}

fn javascript_overload_implementation(context: *const Context, bound: u32) ?*const CallsFunction {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    const bindings = context.front.bindings();
    const binding = bindings.at(bound);
    const name = binding.name.text(context.source);
    var found: ?*const CallsFunction = null;

    var newer = bindings.binding_newest(binding.scope, &.{
        .name = name,
        .source = context.source,
    });

    for (0..bindings.count()) |_| {
        const held = newer orelse break;

        found = javascript_free_function_bound(context, held) orelse found;
        newer = bindings.binding_older(held, &.{ .name = name, .source = context.source });
    }

    assert(newer == null);

    return found;
}

fn javascript_free_function_bound(context: *const Context, bound: u32) ?*const CallsFunction {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    const rows = context.tables.rows_bound(bound);

    for (context.tables.functions()[rows.first..rows.end]) |*function| {
        if (function.container == null) return function;
    }

    return null;
}

fn javascript_signature_for_binding(
    context: *const Context,
    bound: u32,
    call: View,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(bound < context.front.bindings().count());

    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const declaring = context.view(binding.node).declaring_of().javascript;
    if (declaring.kind() != .function_signature) return false;

    return javascript_overloads_value(context, &.{
        .anchor = declaring,
        .awaited = awaited,
        .call = call,
        .name = binding.name.text(context.source),
    }) orelse false;
}

fn javascript_overloads_value(
    context: *const Context,
    options: *const struct {
        anchor: JsView,
        awaited: bool,
        call: View,
        name: []const u8,
    },
) ?bool {
    assert(is_script(context.front.language));
    assert(options.anchor.index() < options.anchor.node_count());

    if (options.name.len == 0) return null;

    const arguments = js_call_arguments_shape(options.call.javascript);
    var tally: OverloadTally = .{};

    switch (options.anchor.kind()) {
        .function_declaration, .function_signature => {
            const block = js_enclosing_statement_block(options.anchor) orelse return null;

            js_collect_function_overloads(context, &tally, &.{
                .arguments = arguments,
                .awaited = options.awaited,
                .block = block,
                .name = options.name,
            });
        },
        .abstract_method_signature, .method_definition, .method_signature => {
            const body = options.anchor.parent() orelse return null;

            js_collect_method_overloads(context, &tally, &.{
                .arguments = arguments,
                .awaited = options.awaited,
                .body = body,
                .is_static = options.anchor.holds(.static_keyword),
                .name = options.name,
            });
        },
        else => return null,
    }

    return tally.result();
}

fn js_enclosing_statement_block(node: JsView) ?JsView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..group_depth_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .ambient_declaration, .export_statement => current = parent,
            else => return parent,
        }
    }

    return null;
}

fn js_collect_function_overloads(
    context: *const Context,
    tally: *OverloadTally,
    options: *const struct {
        arguments: JsCallArgs,
        awaited: bool,
        block: JsView,
        name: []const u8,
    },
) void {
    assert(is_script(context.front.language));
    assert(options.name.len > 0);

    var functions = context.nodes().nodes_of(&.{
        .category = .function,
        .name = options.name,
        .place = .{ .owner = options.block.index() },
    });

    for (0..options.block.node_count()) |_| {
        const statement = (functions.next() orelse break).javascript;
        if (statement.kind() != .function_signature) continue;

        const name_node = statement.child_first_of(.identifier_node) orelse continue;
        if (!std.mem.eql(u8, name_node.text(context.source), options.name)) continue;

        tally.record(context, statement, options.arguments, options.awaited);
    }
}

fn js_collect_method_overloads(
    context: *const Context,
    tally: *OverloadTally,
    options: *const struct {
        arguments: JsCallArgs,
        awaited: bool,
        body: JsView,
        is_static: bool,
        name: []const u8,
    },
) void {
    assert(is_script(context.front.language));
    assert(options.name.len > 0);

    switch (options.body.kind()) {
        .class_body, .interface_body, .object_type => {},
        else => return,
    }

    var members = context.nodes().nodes_of(&.{
        .category = .function,
        .name = options.name,
        .place = .{ .parent = options.body.index() },
        .spelling = .unquoted,
    });

    for (0..options.body.node_count()) |_| {
        const child = (members.next() orelse break).javascript;

        switch (child.kind()) {
            .abstract_method_signature, .method_signature => {},
            else => continue,
        }

        if (child.holds(.static_keyword) != options.is_static) continue;

        const member_name = js_member_name(context, child) orelse continue;
        if (!std.mem.eql(u8, member_name, options.name)) continue;

        tally.record(context, child, options.arguments, options.awaited);
    }
}

fn js_call_arguments_shape(js_call: JsView) JsCallArgs {
    assert(js_call.kind() == .call_expression or js_call.kind() == .new_expression);
    assert(js_call.index() < js_call.node_count());

    const call = js_call.as_call() orelse return .{ .count = 0, .has_spread = false };
    var arguments = call.arguments();
    var count: u32 = 0;
    var has_spread = false;

    for (0..js_call.node_count()) |_| {
        const argument = arguments.next() orelse break;

        if (argument.kind() == .spread_element) {
            has_spread = true;
        } else {
            count += 1;
        }
    }

    return .{ .count = count, .has_spread = has_spread };
}

fn js_arguments_match_signature(
    context: *const Context,
    arguments: JsCallArgs,
    signature: JsView,
) bool {
    assert(is_script(context.front.language));
    assert(signature.index() < signature.node_count());

    const range = js_signature_parameter_range(context, signature);

    assert(range.min <= range.max);

    if (arguments.has_spread) return arguments.count <= range.max;
    return arguments.count >= range.min and arguments.count <= range.max;
}

fn js_signature_parameter_range(context: *const Context, signature: JsView) JsParamRange {
    assert(is_script(context.front.language));
    assert(signature.index() < signature.node_count());

    const parameters = signature.child_first_of(.formal_parameters) orelse {
        return .{ .max = 0, .min = 0 };
    };

    var children = parameters.children();
    var min: u32 = 0;
    var max: u32 = 0;
    var has_rest = false;

    for (0..parameters.node_count()) |step| {
        const parameter = children.next() orelse break;

        if (step == 0) {
            if (js_parameter_is_this(context, parameter)) continue;
        }

        const is_rest = parameter.kind() == .rest_pattern or
            parameter.child_first_of(.rest_pattern) != null;

        if (is_rest) {
            has_rest = true;

            continue;
        }

        const optional = parameter.kind() == .optional_parameter or
            parameter.kind() == .assignment_pattern or
            parameter.holds(.equal);

        if (!optional) min += 1;

        max += 1;
    }

    return .{
        .max = if (has_rest) std.math.maxInt(u32) else max,
        .min = min,
    };
}

fn js_parameter_is_this(context: *const Context, parameter: JsView) bool {
    assert(parameter.index() < parameter.node_count());
    assert(parameter.span().end() <= context.source.len);

    if (parameter.kind() == .this) return true;

    const first = parameter.child_first() orelse return false;
    if (first.kind() == .this) return true;
    if (first.kind() != .identifier_node) return false;
    return std.mem.eql(u8, first.text(context.source), "this");
}

fn ts_signature_is_value(context: *const Context, signature: JsView, awaited: bool) bool {
    assert(is_script(context.front.language));
    assert(signature.index() < signature.node_count());

    const annotation = javascript_return_annotation(signature) orelse return false;
    return ts_annotation_is_value(context, annotation, awaited);
}

fn ts_owner_method_overloads_value(
    context: *const Context,
    options: *const struct {
        awaited: bool,
        call: View,
        is_static: bool,
        method: []const u8,
        owner: []const u8,
    },
) ?bool {
    assert(is_script(context.front.language));
    assert(options.method.len <= context.source.len);

    if (options.owner.len == 0) return null;
    if (options.method.len == 0) return null;

    const arguments = js_call_arguments_shape(options.call.javascript);
    var current = options.owner;

    for (0..alias_depth_max) |_| {
        const container = js_find_type_node(context, current) orelse return null;
        const body = js_container_body(container) orelse return null;
        var tally: OverloadTally = .{};

        js_collect_method_overloads(context, &tally, &.{
            .arguments = arguments,
            .awaited = options.awaited,
            .body = body,
            .is_static = options.is_static,
            .name = options.method,
        });

        if (tally.result()) |value| return value;

        current = js_container_base_name(context, container) orelse return null;
    }

    return null;
}

fn ts_binding_is_void_callable(context: *const Context, bound: u32, awaited: bool) bool {
    const bindings = context.front.bindings();

    assert(is_script(context.front.language));
    assert(bound < bindings.count());

    const binding = bindings.at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const declaring = context.view(binding.node).declaring_of().javascript;
    if (declaring.kind() != .variable_declarator) return false;

    const annotation = declaring.child_first_of(.type_annotation) orelse return false;
    return ts_annotation_is_void_callable(context, annotation, awaited);
}

fn ts_enclosing_class_field_is_void(
    context: *const Context,
    node: JsView,
    method: []const u8,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(node.index() < node.node_count());
    assert(method.len > 0);

    var current = node.parent();

    for (0..node.node_count()) |_| {
        const held = current orelse return false;

        switch (held.kind()) {
            .abstract_class_declaration, .class, .class_declaration => {
                if (ts_container_field_is_void(context, held, method, awaited)) return true;

                const base = js_container_base_name(context, held) orelse return false;

                return ts_owner_field_is_void_callable(
                    context,
                    &.{ .method = method, .owner = base },
                    awaited,
                );
            },
            .function_declaration,
            .function_expression,
            .generator_function,
            .generator_function_declaration,
            => return false,
            else => {},
        }

        current = held.parent();
    }

    return false;
}

fn ts_owner_field_is_void_callable(
    context: *const Context,
    options: *const struct { method: []const u8, owner: []const u8 },
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(options.method.len <= context.source.len);

    if (options.owner.len == 0) return false;
    if (options.method.len == 0) return false;

    var current = options.owner;

    for (0..alias_depth_max) |_| {
        const container = js_find_type_node(context, current) orelse {
            const alias_rhs = ts_type_alias_rhs(context, current) orelse return false;
            if (alias_rhs.kind() != .object_type) return false;
            return ts_body_field_is_void(context, alias_rhs, options.method, awaited);
        };

        if (ts_container_field_is_void(context, container, options.method, awaited)) return true;

        current = js_container_base_name(context, container) orelse return false;
    }

    return false;
}

fn ts_container_field_is_void(
    context: *const Context,
    container: JsView,
    method: []const u8,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(container.index() < container.node_count());
    assert(method.len > 0);

    const body = js_container_body(container) orelse return false;
    return ts_body_field_is_void(context, body, method, awaited);
}

fn ts_body_field_is_void(
    context: *const Context,
    body: JsView,
    method: []const u8,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(body.index() < body.node_count());
    assert(method.len > 0);

    var children = body.children();

    for (0..body.node_count()) |_| {
        const member = children.next() orelse break;

        switch (member.kind()) {
            .field_definition, .property_signature, .public_field_definition => {
                const name = js_member_name(context, member) orelse continue;
                if (!std.mem.eql(u8, name, method)) continue;

                const annotation = member.child_first_of(.type_annotation) orelse continue;
                if (ts_annotation_is_void_callable(context, annotation, awaited)) return true;
            },
            .method_definition => {
                const name = js_member_name(context, member) orelse continue;
                if (!std.mem.eql(u8, name, "constructor")) continue;

                if (ts_constructor_parameter_field_is_void(context, member, method, awaited)) {
                    return true;
                }
            },
            else => {},
        }
    }

    return false;
}

fn ts_constructor_parameter_field_is_void(
    context: *const Context,
    ctor: JsView,
    method: []const u8,
    awaited: bool,
) bool {
    assert(ctor.kind() == .method_definition);
    assert(method.len > 0);

    const parameters = ctor.child_first_of(.formal_parameters) orelse return false;
    var children = parameters.children();

    for (0..parameters.node_count()) |_| {
        const parameter = children.next() orelse break;
        if (!js_is_parameter_property(context, parameter)) continue;

        const name = js_parameter_name(context, parameter) orelse continue;
        if (!std.mem.eql(u8, name, method)) continue;

        const annotation = parameter.child_first_of(.type_annotation) orelse continue;
        if (ts_annotation_is_void_callable(context, annotation, awaited)) return true;
    }

    return false;
}

fn js_is_parameter_property(context: *const Context, parameter: JsView) bool {
    assert(parameter.index() < parameter.node_count());
    assert(parameter.span().end() <= context.source.len);

    if (parameter.child_first_of(.accessibility_modifier) != null) return true;
    if (parameter.child_first_of(.override_modifier) != null) return true;

    var positions = parameter.positions();

    for (0..parameter.token_end() - parameter.token_start() + 1) |_| {
        const position = positions.next() orelse return false;
        if (parameter.token_kind(position) != .identifier) continue;
        if (std.mem.eql(u8, context.text(parameter.token_at(position)), "readonly")) return true;
    }

    return false;
}

fn js_parameter_name(context: *const Context, parameter: JsView) ?[]const u8 {
    assert(parameter.index() < parameter.node_count());
    assert(parameter.span().end() <= context.source.len);

    var children = parameter.children();

    for (0..parameter.node_count()) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            .identifier_node => return child.text(context.source),
            else => return null,
        }
    }

    return null;
}

fn js_find_type_node(context: *const Context, wanted: []const u8) ?JsView {
    assert(is_script(context.front.language));
    assert(wanted.len > 0);

    var containers = context.nodes().nodes_of(&.{ .category = .@"struct", .name = wanted });

    for (0..context.front.nodes_of(.@"struct").len) |_| {
        const node = (containers.next() orelse break).javascript;

        switch (node.kind()) {
            .abstract_class_declaration, .class, .class_declaration, .interface_declaration => {},
            else => continue,
        }

        const name = js_type_declaration_name(context, node) orelse continue;
        if (std.mem.eql(u8, name, wanted)) return node;
    }

    return null;
}

fn js_type_declaration_name(context: *const Context, node: JsView) ?[]const u8 {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    var children = node.children();

    for (0..node.node_count()) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .decorator => continue,
            .identifier_node, .type_identifier => return child.text(context.source),
            else => return null,
        }
    }

    return null;
}

fn js_container_body(container: JsView) ?JsView {
    assert(container.index() < container.node_count());

    return switch (container.kind()) {
        .abstract_class_declaration, .class, .class_declaration => container.child_first_of(
            .class_body,
        ),
        .interface_declaration => container.child_first_of(.interface_body) orelse
            container.child_first_of(.object_type),
        else => null,
    };
}

fn js_container_base_name(context: *const Context, container: JsView) ?[]const u8 {
    assert(container.index() < container.node_count());
    assert(container.span().end() <= context.source.len);

    if (container.kind() == .interface_declaration) {
        const extends = container.child_first_of(.extends_type_clause) orelse return null;
        const first = extends.child_first() orelse return null;
        return js_type_head_name(context, first);
    }

    const heritage = container.child_first_of(.class_heritage) orelse return null;
    const extends = heritage.child_first_of(.extends_clause) orelse return null;
    const first = extends.child_first() orelse return null;
    return js_type_head_name(context, first);
}

fn js_type_head_name(context: *const Context, node: JsView) ?[]const u8 {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    return switch (node.kind()) {
        .identifier_node, .type_identifier => node.text(context.source),
        .generic_type => blk: {
            const head = node.child_first() orelse break :blk null;

            break :blk switch (head.kind()) {
                .identifier_node, .type_identifier => head.text(context.source),
                else => null,
            };
        },
        else => null,
    };
}

fn js_member_name(context: *const Context, member: JsView) ?[]const u8 {
    assert(member.index() < member.node_count());
    assert(member.span().end() <= context.source.len);

    var children = member.children();

    for (0..member.node_count()) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            .identifier_node, .private_property_identifier, .property_identifier => {
                return child.text(context.source);
            },
            .string_node => return safety.unquoted(child.text(context.source)),
            else => return null,
        }
    }

    return null;
}

fn ts_type_alias_rhs(context: *const Context, wanted: []const u8) ?JsView {
    assert(is_script(context.front.language));
    assert(wanted.len > 0);

    var aliases = context.nodes().nodes_of(&.{ .category = .declaration, .name = wanted });

    for (0..context.front.nodes_of(.declaration).len) |_| {
        const node = (aliases.next() orelse break).javascript;
        if (node.kind() != .type_alias_declaration) continue;

        const name_node = node.child_first_of(.type_identifier) orelse continue;
        if (!std.mem.eql(u8, name_node.text(context.source), wanted)) continue;

        const rhs = node.children().last() orelse continue;
        if (rhs.index() == name_node.index()) continue;
        return rhs;
    }

    return null;
}

fn ts_annotation_is_void_callable(
    context: *const Context,
    annotation: JsView,
    awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(annotation.index() < annotation.node_count());

    if (annotation.kind() != .type_annotation) return false;

    const inner = annotation.child_first() orelse return false;
    return ts_type_is_void_callable(context, inner, awaited);
}

fn ts_type_is_void_callable(context: *const Context, root: JsView, awaited: bool) bool {
    assert(is_script(context.front.language));
    assert(root.index() < root.node_count());

    var stack: [ts_type_work_max]JsView = undefined;
    var count: u32 = 1;
    var expansions: u32 = 0;
    var saw_callable = false;

    stack[0] = root;

    for (0..ts_type_work_max * 2) |_| {
        if (count == 0) return saw_callable;

        count -= 1;

        const current = stack[count];

        switch (current.kind()) {
            .null, .undefined => {},
            .parenthesized_type => {
                const inner = current.child_first() orelse return false;
                if (count >= ts_type_work_max) return false;

                stack[count] = inner;
                count += 1;
            },
            .union_type => {
                var members = current.children();

                for (0..ts_type_work_max) |_| {
                    const member = members.next() orelse break;
                    if (count >= ts_type_work_max) return false;

                    stack[count] = member;
                    count += 1;
                }
            },
            .function_type => {
                if (!ts_function_type_is_void(context, current, awaited)) return false;

                saw_callable = true;
            },
            .type_identifier => {
                const name = current.text(context.source);

                if (scan.word_in(&js_void_callable_names, name)) {
                    saw_callable = true;
                } else if (expansions < alias_depth_max) {
                    const rhs = ts_type_alias_rhs(context, name) orelse return false;
                    if (count >= ts_type_work_max) return false;

                    expansions += 1;
                    stack[count] = rhs;
                    count += 1;
                } else {
                    return false;
                }
            },
            .literal_type, .predefined_type => {
                if (!ts_leaf_is_nullable_void(context, current)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn ts_function_type_is_void(context: *const Context, function_type: JsView, awaited: bool) bool {
    assert(function_type.kind() == .function_type);
    assert(function_type.index() < function_type.node_count());

    const returned = function_type.children().last() orelse return false;
    if (returned.kind() == .formal_parameters) return false;
    if (returned.kind() == .type_parameters) return false;
    return !ts_type_node_is_value(context, returned, awaited);
}

fn ts_leaf_is_nullable_void(context: *const Context, leaf: JsView) bool {
    assert(is_script(context.front.language));
    assert(leaf.index() < context.front.node_count());

    const start = leaf.token_start();
    const end = leaf.token_end();

    assert(start <= end);

    var found: ?[]const u8 = null;

    for (start..end) |offset| {
        const position: u32 = @intCast(offset);
        if (leaf.token_kind(position) == .comment) continue;
        if (found != null) return false;

        found = leaf.token_at(position).text(context.source);
    }

    const text = found orelse return false;
    return scan.word_in(&js_void_nullable_types, text);
}

fn javascript_unwrap_expression(root: JsView) JsView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..group_depth_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .instantiation_expression,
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

fn javascript_callee_returns_a_value(
    context: *const Context,
    start_function: *const CallsFunction,
    start_awaited: bool,
) bool {
    assert(is_script(context.front.language));
    assert(start_function.node < context.front.node_count());

    var function_current = start_function;
    var awaited_current = start_awaited;

    for (0..alias_depth_max) |_| {
        const view = context.view(function_current.node);

        assert(view == .javascript);

        const js_view = view.javascript;
        if (javascript_is_generator(js_view)) return true;

        if (function_current.is_async) {
            if (!awaited_current) return true;
        }

        if (javascript_return_annotation(js_view)) |annotation| {
            return ts_annotation_is_value(context, annotation, awaited_current);
        }

        if (!function_current.value) return false;
        if (js_view.kind() != .arrow_function) return true;

        const arrow_call = javascript_arrow_body_call(js_view) orelse return true;
        const inner_call = context.view(arrow_call.call.index());
        const callee = javascript_callee_of(context, inner_call) orelse return true;

        if (javascript_call_known_void(context, &callee)) return false;

        const function_next = javascript_local_target_of(context, inner_call, &callee) orelse {
            return true;
        };

        function_current = function_next;
        awaited_current = arrow_call.awaited;
    }

    return true;
}

fn javascript_is_generator(node: JsView) bool {
    assert(node.index() < node.node_count());

    return switch (node.kind()) {
        .generator_function, .generator_function_declaration => true,
        .method_definition => node.holds(.star),
        else => false,
    };
}

fn javascript_return_annotation(node: JsView) ?JsView {
    assert(node.index() < node.node_count());

    return node.child_first_of(.type_annotation) orelse
        node.child_first_of(.type_predicate_annotation) orelse
        node.child_first_of(.asserts_annotation);
}

fn javascript_arrow_body_call(arrow: JsView) ?JsArrowCall {
    assert(arrow.kind() == .arrow_function);
    assert(arrow.index() < arrow.node_count());

    const function = arrow.as_function() orelse return null;
    const body = function.body() orelse return null;
    if (body.kind() == .statement_block) return null;

    var inner = javascript_unwrap_expression(body);
    var awaited = false;

    if (inner.kind() == .await_expression) {
        awaited = true;
        inner = javascript_unwrap_expression(inner.child_first() orelse return null);
    }

    if (inner.kind() != .call_expression) return null;
    return .{ .awaited = awaited, .call = inner };
}

fn javascript_call_known_void(context: *const Context, callee: *const JsCallee) bool {
    assert(is_script(context.front.language));
    assert(callee.method.len > 0);

    const conventions = context.conventions;

    if (!callee.has_receiver) {
        if (binding_index_at(context, callee.spelled.span()) == null) {
            return scan.word_listed(conventions.call_void_names, callee.name);
        }

        return false;
    }

    if (callee.qualified) |qualified| {
        if (scan.word_listed(conventions.call_void_names, qualified)) return true;
    }

    if (scan.word_listed(conventions.call_void_methods, callee.method)) return true;
    return scan.word_in(&js_void_methods, callee.method);
}

fn javascript_local_target_of(
    context: *const Context,
    call: View,
    callee: *const JsCallee,
) ?*const CallsFunction {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    if (!callee.has_receiver) {
        const bound = binding_index_at(context, callee.spelled.span()) orelse return null;
        return javascript_function_for_binding(context, bound);
    }

    const held = call.as_call() orelse return null;
    const receiver = held.receiver() orelse return null;

    const owner = context.tables.receiver_type_of(&.{
        .node = call,
        .receiver = receiver,
    }) orelse return null;

    return context.tables.method_of(&.{ .held = owner, .name = callee.method });
}

fn ts_annotation_is_value(context: *const Context, annotation: JsView, awaited: bool) bool {
    assert(is_script(context.front.language));
    assert(annotation.index() < context.front.node_count());

    return switch (annotation.kind()) {
        .asserts, .asserts_annotation => false,
        .type_predicate, .type_predicate_annotation => true,
        .type_annotation => {
            const inner = annotation.child_first() orelse return true;
            return ts_type_node_is_value(context, inner, awaited);
        },
        else => true,
    };
}

fn ts_type_node_is_value(context: *const Context, root: JsView, awaited: bool) bool {
    assert(is_script(context.front.language));
    assert(root.index() < context.front.node_count());

    var stack: [ts_type_work_max]JsView = undefined;
    var count: u32 = 1;
    var aliases: TsAliases = .{};

    stack[0] = root;

    for (0..ts_type_work_max * 2) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = stack[count];

        switch (current.kind()) {
            .asserts, .asserts_annotation, .undefined => {},
            .parenthesized_type => {
                const inner = current.child_first() orelse return true;
                if (count >= ts_type_work_max) return true;

                stack[count] = inner;
                count += 1;
            },
            .union_type => {
                var members = current.children();

                for (0..ts_type_work_max) |_| {
                    const member = members.next() orelse break;
                    if (count >= ts_type_work_max) return true;

                    stack[count] = member;
                    count += 1;
                }
            },
            .generic_type => {
                const unwrapped = aliases.target_of(context, current) orelse blk: {
                    if (!awaited) return true;

                    break :blk ts_promise_payload(context, current) orelse return true;
                };

                if (count >= ts_type_work_max) return true;

                stack[count] = unwrapped;
                count += 1;
            },
            .literal_type, .predefined_type, .type_identifier => {
                if (ts_leaf_is_void(context, current)) continue;

                const target = aliases.target_of(context, current) orelse return true;
                if (count >= ts_type_work_max) return true;

                stack[count] = target;
                count += 1;
            },
            else => return true,
        }
    }

    return true;
}

fn ts_promise_payload(context: *const Context, generic: JsView) ?JsView {
    assert(generic.kind() == .generic_type);
    assert(generic.index() < context.front.node_count());

    const head = generic.child_first() orelse return null;
    if (head.kind() != .type_identifier) return null;
    if (!scan.word_in(&js_promise_types, head.text(context.source))) return null;

    const arguments = generic.child_first_of(.type_arguments) orelse return null;
    return arguments.child_first();
}

fn ts_leaf_is_void(context: *const Context, leaf: JsView) bool {
    assert(is_script(context.front.language));
    assert(leaf.index() < context.front.node_count());

    const start = leaf.token_start();
    const end = leaf.token_end();

    assert(start <= end);

    var found: ?[]const u8 = null;

    for (start..end) |offset| {
        const position: u32 = @intCast(offset);
        if (leaf.token_kind(position) == .comment) continue;
        if (found != null) return false;

        found = leaf.token_at(position).text(context.source);
    }

    const text = found orelse return false;
    return scan.word_in(&js_void_types, text);
}

fn python_has_package_marker(context: *const Context) bool {
    assert(context.front.language == .python);
    assert(context.path.len <= std.math.maxInt(u32));

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;

    const located = decoded_path(imports, context.path) orelse return false;
    var directory = scylla.path.directory_of(located);

    imports.consulted = true;

    for (0..fixture_walk_max) |_| {
        if (directory.len == 0) return false;
        if (directory_has_python_marker(imports.io, directory)) return true;

        const segment = scylla.path.file_name(directory);
        if (scan.word_in(&python_test_roots, segment)) return false;

        const parent = scylla.path.directory_of(directory);
        if (parent.len == 0) return false;
        if (parent.len == directory.len) return false;

        directory = parent;
    }

    return false;
}

fn decoded_path(imports: *Imports, raw: []const u8) ?[]const u8 {
    assert(raw.len > 0);
    assert(raw.len <= std.math.maxInt(u32));

    scylla.uri.decode(&imports.located, raw) catch |err| switch (err) {
        error.Overflow => return null,
        error.SchemeNotFile => return raw,
    };

    if (imports.located.empty()) return null;
    return imports.located.const_slice();
}

fn directory_has_python_marker(io: std.Io, directory: []const u8) bool {
    assert(directory.len > 0);
    assert(directory.len <= path_buffer_max);

    var candidate: [path_buffer_max]u8 = undefined;

    for (python_package_files) |marker| {
        const length = scylla.path.join(&candidate, &.{
            .base = directory,
            .relative = marker,
        }) catch |err| switch (err) {
            error.Overflow => continue,
        };

        if (scylla.path.is_file(io, candidate[0..length])) return true;
    }

    return false;
}

fn path_holds_segment(path: []const u8, comptime directories: []const []const u8) bool {
    comptime assert(directories.len > 0);
    assert(path.len <= std.math.maxInt(u32));

    var segments = scylla.path.segments(path);

    for (0..path.len + 1) |_| {
        const segment = segments.next() orelse return false;
        if (scan.word_in(directories, segment)) return true;
    }

    return false;
}

fn report(context: *const Context, sink: *Sink, node: View, name: []const u8, values: u32) void {
    assert(node.index() < context.front.node_count());
    assert(name.len <= context.source.len);

    const span = node.span();
    const prefix = context.grammar.discard_prefix;
    const spelled = scan.utf8_or(&.{ .bytes = name, .fallback = "the call" });

    comptime assert(discard_blanks.len == discard_blank.len * (value_count_max - 1));

    assert(span.length > 0);
    assert(span.end() <= context.source.len);
    assert(values <= value_count_max);

    const withheld = context.front.language == .python and
        python_fix_shadows_discard(context, node);

    const plain = prefix.len == 0 or values == 0 or withheld;

    if (plain) {
        sink.report_formatted(span, "the value {s} returns is discarded", .{spelled});

        return;
    }

    const blanks = discard_blanks[0 .. (values - 1) * discard_blank.len];

    sink.fix_begin("Discard the return value", .safe, null);
    sink.fix_edit_formatted(.{ .offset = span.offset, .length = 0 }, "{s}{s}", .{ blanks, prefix });
    sink.report_fixed_formatted(span, "the value {s} returns is discarded", .{spelled});
}

fn python_fix_shadows_discard(context: *const Context, node: View) bool {
    assert(context.front.language == .python);
    assert(node.index() < context.front.node_count());

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return std.mem.findScalar(u8, context.source, '_') != null,
    };

    if (semantic.scope_count() == 0) return false;

    const target_scope = python_enclosing_scope(context, semantic, node);

    if (python_scope_binds_discard_symbol(context, semantic, target_scope)) return true;
    return context.discard_reads_of().from_outside(target_scope);
}

fn python_enclosing_scope(
    context: *const Context,
    semantic: *const PythonSemantic,
    node: View,
) u32 {
    assert(semantic.scope_count() > 0);
    assert(node.index() < node.node_count());

    var current = node.boundary_above();

    for (0..node.index() + 1) |_| {
        const held = current orelse return 0;
        var scopes = context.scopes().opened_by(held.index());

        for (0..semantic.scope_count()) |_| {
            const scope = scopes.next() orelse break;

            switch (semantic.scope_at(scope).kind) {
                .class, .function, .lambda, .module => return scope,
                else => {},
            }
        }

        current = held.boundary_above();
    }

    return 0;
}

fn python_scope_binds_discard_symbol(
    context: *const Context,
    semantic: *const PythonSemantic,
    target_scope: u32,
) bool {
    assert(context.front.language == .python);
    assert(target_scope < semantic.scope_count());

    const name = DiscardReads.discard_name;
    var newer = semantic.binding_newest(target_scope, &.{ .name = name, .source = context.source });

    for (0..semantic.count() + 1) |_| {
        const index = newer orelse return false;
        const binding = semantic.at(index);

        newer = semantic.binding_older(index, &.{ .name = name, .source = context.source });

        if (binding.kind.imports()) return true;
        if (binding.kind.defines()) return true;
        if (binding.kind == .type_alias) return true;
        if (binding.kind == .global) return true;
        if (binding.kind == .nonlocal) return true;
    }

    return false;
}

fn statement_of(context: *const Context, call: View) ?Statement {
    assert(call.category() == .call);

    if (direct_statement_of(context, call)) |node| {
        return .{ .fixable = true, .node = node };
    }

    if (context.front.language != .python) return null;
    return python_compound_statement_of(context, call);
}

fn direct_statement_of(context: *const Context, call: View) ?View {
    assert(call.category() == .call);

    const held = awaited_by(context, call) orelse call;
    const parent = held.parent() orelse return null;
    const node = if (parent.category() == .expression) parent else held;
    const holder = node.parent() orelse return null;
    if (!safety.holds_statements(holder)) return null;

    if (context.front.language == .zig) {
        if (zig_in_expression_position(node)) return null;
    }

    if (context.front.language == .python) {
        if (holder.python.kind() == .if_exp) return null;
    }

    const inner = held.span();
    const opening = safety.span_start(context, inner);
    if (opening >= context.tokens.len) return null;

    const head = context.pairs.receiver_start(opening);

    assert(head <= opening);

    switch (safety.header_part_of(context, .{ .head = head, .held = held })) {
        .condition => return null,
        .outside => if (!stream.opens_a_statement(context.tokens, head)) return null,
        .statement => {},
    }

    if (context.tokens[opening].is_keyword(.assert)) return null;
    if (context.is_assertion(call)) return null;

    const outer = node.span();
    if (head != safety.span_start(context, outer)) return null;
    if (!ends_the_statement(context, .{ .inner = inner, .outer = outer })) return null;
    if (!closes_a_statement(context, .{ .inner = inner, .outer = outer })) return null;

    if (context.front.language == .python) {
        if (in_raises_context_last(context, &.{ .holder = holder, .node = node })) return null;
    }

    if (!context.conventions.statements_need_a_function) return node;
    if (node.ancestor_of(.function) != null) return node;
    if (node.ancestor_of(.lambda) != null) return node;
    return null;
}

fn zig_in_expression_position(node: View) bool {
    assert(node == .zig);
    assert(node.index() < node.node_count());

    var current = node.zig;

    for (0..group_depth_max * 2) |step| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .@"comptime", .@"if", .@"nosuspend", .@"suspend" => {},
            .block, .@"defer", .@"errdefer" => return false,
            .@"for", .@"while" => {
                const loop = parent.as_statement() orelse return false;
                const last = loop.else_branch() orelse return false;
                if (last.index() != current.index()) return false;
            },
            .grouped_expression => if (step == 0) return false,
            else => return step > 0,
        }

        current = parent;
    }

    return false;
}

fn python_compound_statement_of(context: *const Context, call: View) ?Statement {
    assert(context.front.language == .python);
    assert(call.category() == .call);

    if (context.is_assertion(call)) return null;

    const held = awaited_by(context, call) orelse call;
    var current = held.python;
    var nested = false;

    for (0..group_depth_max * 2) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .expr => {
                if (!nested) return null;

                const holder = parent.parent() orelse return null;
                const holder_view = context.view(holder.index());
                if (!safety.holds_statements(holder_view)) return null;

                if (in_raises_context_last(context, &.{
                    .holder = holder_view,
                    .node = context.view(parent.index()),
                })) {
                    return null;
                }

                return .{ .fixable = false, .node = held };
            },
            .parenthesized => {
                current = parent;
                nested = true;
            },
            .bool_op => {
                const first = parent.child_first() orelse return null;
                const last = parent.children().last() orelse return null;
                if (first.index() == last.index()) return null;
                if (last.index() != current.index()) return null;

                current = parent;
                nested = true;
            },
            .if_exp => {
                const body = parent.child_at(0) orelse return null;
                const orelse_arm = parent.child_at(2) orelse return null;

                const is_arm = current.index() == body.index() or
                    current.index() == orelse_arm.index();

                if (!is_arm) return null;

                current = parent;
                nested = true;
            },
            else => return null,
        }
    }

    return null;
}

fn in_raises_context_last(
    context: *const Context,
    options: *const struct { holder: View, node: View },
) bool {
    assert(context.front.language == .python);
    assert(options.holder.index() < context.front.node_count());
    assert(options.node.index() < context.front.node_count());

    const py_holder = switch (options.holder) {
        .python => |held| held,
        else => return false,
    };

    if (py_holder.kind() != .block) return false;

    const py_node = switch (options.node) {
        .python => |held| held,
        else => return false,
    };

    if (py_node.sibling_next() != null) return false;

    const above = py_holder.parent() orelse return false;

    switch (above.kind()) {
        .async_with, .with => {},
        else => return false,
    }

    var items = above.children_of(.with_item);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const expression = item.child_first() orelse continue;
        const call = context.view(expression.index()).as_call() orelse continue;
        const named = call.name_token() orelse continue;
        if (scan.word_listed(&python_raises_methods, context.front_text(named))) return true;

        const callee = call.callee() orelse continue;
        if (callee != .python) continue;

        if (python_origins.names_origin(context, callee.python, &python_raises_origins)) {
            return true;
        }
    }

    return false;
}

fn awaited_by(context: *const Context, call: View) ?View {
    assert(call.category() == .call);

    const parent = call.parent() orelse return null;
    if (parent.category() != .expression) return null;

    const first = safety.span_start(context, parent.span());
    const last = safety.span_end(context, parent.span());
    const start = safety.span_start(context, call.span());
    const end = safety.span_end(context, call.span());
    if (start < first) return null;
    if (end > last) return null;

    const prefixed = first + 1 == start and end == last;
    if (prefixed) return if (awaits_at(context, first)) parent else null;

    const postfixed = first == start and end + 2 == last;
    if (!postfixed) return null;
    if (!context.tokens[end].is_punctuation(.dot)) return null;
    if (!awaits_at(context, end + 1)) return null;
    return parent;
}

fn awaits_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind != .keyword) return false;
    return std.mem.eql(u8, context.text(token), await_word);
}

fn ends_the_statement(context: *const Context, options: struct { inner: Span, outer: Span }) bool {
    assert(options.inner.end() <= context.source.len);
    assert(options.outer.end() <= context.source.len);

    const first = safety.span_end(context, options.inner);
    const last = @max(safety.span_end(context, options.outer), first);

    assert(first <= last);
    assert(last <= context.tokens.len);

    for (context.tokens[first..last]) |token| {
        if (token.is_punctuation(.semicolon)) continue;

        switch (token.kind) {
            .comment, .newline => {},
            else => return false,
        }
    }

    return true;
}

fn closes_a_statement(context: *const Context, options: struct { inner: Span, outer: Span }) bool {
    assert(options.inner.end() <= context.source.len);
    assert(options.outer.end() <= context.source.len);

    if (!context.grammar.statements_end_with_semicolon) return true;

    const first = safety.span_end(context, options.inner);
    const last = @max(safety.span_end(context, options.outer), first);

    assert(first <= last);
    assert(last <= context.tokens.len);

    if (last < context.tokens.len) {
        if (context.tokens[last].is_punctuation(.semicolon)) return true;
    }

    for (context.tokens[first..last]) |token| {
        if (token.is_punctuation(.semicolon)) return true;
    }

    return false;
}

fn callee_text(context: *const Context, options: struct { call: View, spelled: View }) ?[]const u8 {
    assert(options.call.span().end() <= context.source.len);
    assert(options.call.category() == .call);
    assert(options.spelled.span().end() <= context.source.len);

    if (options.call == .odin) {
        if (safety.odin_qualified_call_name(context, options.call)) |qualified| {
            return qualified;
        }
    }

    const held = options.call.as_call() orelse return null;
    const span = options.spelled.span();
    const receiver = held.receiver();

    assert(span.end() <= context.source.len);

    const receives = if (receiver) |owner|
        owner.span().offset == span.offset and owner.span().length == span.length
    else
        false;

    if (!receives) return callee_of(context.span_text(span));

    const named = held.name_token() orelse return null;

    assert(named < context.front.tokens().len);

    return context.front_text(named);
}

fn callee_of(written: []const u8) []const u8 {
    assert(written.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (written, 0..) |byte, index| {
        switch (byte) {
            ')', ']' => start = index + 1,
            else => {},
        }
    }

    assert(start <= written.len);

    const rest = std.mem.trimStart(u8, written[start..], scan.ascii_whitespace);
    const dotted = if (std.mem.startsWith(u8, rest, ".")) rest[1..] else rest;
    const callee = std.mem.trimStart(u8, dotted, scan.ascii_whitespace);

    assert(callee.len <= written.len - start);

    return callee;
}

fn leaf_of(name: []const u8) []const u8 {
    assert(name.len > 0);

    const dot = std.mem.findScalarLast(u8, name, '.') orelse return name;

    assert(dot < name.len);
    assert(name[dot] == '.');

    return name[dot + 1 ..];
}

fn discards_a_value(
    context: *const Context,
    call: View,
    callee: *const Callee,
    awaited: bool,
) Discard {
    assert(call.category() == .call);
    assert(callee.method.len <= callee.name.len);

    if (context.front.language == .python) {
        return python_discards_a_value(context, call, callee, awaited);
    }

    if (owned_value(context, call, callee.method, awaited)) |value| return value;
    if (discards_nothing(context, call, callee, awaited)) return .none;

    const local = names_a_local(context, .{ .call = call, .spelled = callee.spelled });

    return returns_a_value(context, call, callee, .{ .awaited = awaited, .local = local });
}

fn python_discards_a_value(
    context: *const Context,
    call: View,
    callee: *const Callee,
    awaited: bool,
) Discard {
    assert(context.front.language == .python);
    assert(call.category() == .call);

    const held = call.as_call() orelse return .none;
    const receiver = held.receiver();

    if (receiver == null) {
        return python_bare_discards_a_value(context, callee, awaited);
    }

    if (std.mem.eql(u8, callee.method, "write")) {
        if (context.tables.receiver_type_of(&.{ .node = call, .receiver = receiver.? })) |owner| {
            if (context.tables.method_of(&.{ .held = owner, .name = "write" })) |function| {
                return callee_returns_a_value(context, function, awaited);
            }
        }

        if (python_receiver_is_void_writer(context, &.{
            .call = call,
            .receiver = receiver.?,
        })) {
            return .none;
        }
    }

    if (owned_value(context, call, callee.method, awaited)) |value| return value;

    const conventions = context.conventions;
    const head = qualified_head(context, &.{ .call = call, .spelled = callee.spelled });

    if (head.len > 0) {
        var import_buffer: [import_path_max]u8 = undefined;
        const imported = python_receiver_import_name(context, callee.spelled, &import_buffer);

        if (python_matches_void_or_exempt(context, &.{
            .head = head,
            .imported = imported,
            .name = callee.name,
        })) {
            return .none;
        }

        const matched = python_matches_value_name(context, &.{
            .awaited = awaited,
            .head = head,
            .imported = imported,
            .name = callee.name,
        });

        if (matched != .none) return matched;
    }

    if (scan.word_listed(conventions.call_void_methods, callee.method)) return .none;

    if (scan.word_in(&python_value_methods_niladic, callee.method)) {
        return if (arguments_are_empty(context, call)) .value else .none;
    }

    return if (scan.word_listed(conventions.call_value_methods, callee.method)) .value else .none;
}

fn python_bare_discards_a_value(
    context: *const Context,
    callee: *const Callee,
    awaited: bool,
) Discard {
    assert(context.front.language == .python);
    assert(callee.name.len <= context.source.len);

    if (binding_index_at(context, callee.spelled.span())) |binding_index| {
        return python_bound_discards_a_value(context, binding_index, callee, awaited);
    }

    if (python_is_void_or_exempt_name(context, callee.name)) return .none;
    return python_value_name_discard(context, callee.name, awaited);
}

fn python_bound_discards_a_value(
    context: *const Context,
    binding_start: u32,
    callee: *const Callee,
    awaited: bool,
) Discard {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(binding_start < bindings.count());

    var current = binding_start;
    var tail_buffer: [import_path_max]u8 = undefined;
    var tail_start: usize = import_path_max;

    for (0..alias_depth_max) |_| {
        const binding = bindings.at(current);

        switch (binding.class) {
            .function => {
                if (tail_start != import_path_max) return .none;
                return python_node_returns_a_value(context, binding.node, awaited);
            },
            .parameter => return .none,
            .import => return python_import_node_discards(
                context,
                binding.node,
                tail_buffer[tail_start..],
                awaited,
            ),
            .local, .constant => {
                const value = python_bound_value(context, binding.node) orelse break;
                var part_buffer: [import_path_max]u8 = undefined;
                const dotted = python_dotted_path(context, value.span(), &part_buffer) orelse break;

                if (!prepend_tail(&tail_buffer, &tail_start, dotted.tail)) return .none;

                if (binding_index_at(context, dotted.head.span())) |binding_next| {
                    if (binding_next == current) return .none;

                    current = binding_next;

                    continue;
                }

                return python_combined_discards(context, &.{
                    .awaited = awaited,
                    .head_text = context.text(dotted.head),
                    .tail_text = tail_buffer[tail_start..],
                });
            },
            else => break,
        }
    }

    if (std.mem.eql(u8, callee.name, context.span_text(callee.spelled.span()))) return .none;
    if (python_is_void_or_exempt_name(context, callee.name)) return .none;

    const named = python_value_name_discard(context, callee.name, awaited);
    if (named != .none) return named;

    const function = context.tables.function_of(callee.name) orelse return .none;
    return callee_returns_a_value(context, function, awaited);
}

fn python_import_node_discards(
    context: *const Context,
    node_index: u32,
    tail: []const u8,
    awaited: bool,
) Discard {
    assert(context.front.language == .python);
    assert(node_index <= context.front.node_count());
    assert(tail.len <= import_path_max);

    var buffer: [import_path_max]u8 = undefined;
    const qualified = python_import_qualified_name(context, node_index, tail, &buffer) orelse
        return .none;

    if (python_is_void_or_exempt_name(context, qualified)) return .none;
    return python_value_name_discard(context, qualified, awaited);
}

fn python_combined_discards(
    context: *const Context,
    options: *const struct { awaited: bool, head_text: []const u8, tail_text: []const u8 },
) Discard {
    assert(context.front.language == .python);
    assert(options.head_text.len > 0);
    assert(options.tail_text.len <= import_path_max);

    var buffer: [import_path_max]u8 = undefined;
    if (options.head_text.len + options.tail_text.len > buffer.len) return .none;

    @memcpy(buffer[0..options.head_text.len], options.head_text);
    @memcpy(buffer[options.head_text.len..][0..options.tail_text.len], options.tail_text);

    const combined = buffer[0 .. options.head_text.len + options.tail_text.len];
    if (python_is_void_or_exempt_name(context, combined)) return .none;
    return python_value_name_discard(context, combined, options.awaited);
}

fn python_bound_value(context: *const Context, node_index: u32) ?View {
    assert(context.front.language == .python);
    assert(node_index <= context.front.node_count());

    if (node_index >= context.front.node_count()) return null;

    const declaration = context.view(node_index).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn prepend_tail(buffer: *[import_path_max]u8, start: *usize, part: []const u8) bool {
    assert(start.* <= buffer.len);
    assert(part.len <= buffer.len);

    if (part.len == 0) return true;
    if (part.len > start.*) return false;

    start.* -= part.len;
    @memcpy(buffer[start.*..][0..part.len], part);

    return true;
}

fn python_dotted_path(
    context: *const Context,
    span: Span,
    buffer: *[import_path_max]u8,
) ?DottedPath {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    const tokens = context.tokens_in(span);
    var head: ?Token = null;
    var expect_dot = false;
    var length: usize = 0;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (head == null) {
            if (token.kind != .identifier) return null;

            head = token;
            expect_dot = true;

            continue;
        }

        if (expect_dot) {
            if (!token.is_punctuation(.dot)) return null;

            expect_dot = false;

            continue;
        }

        if (token.kind != .identifier) return null;

        const segment = context.text(token);
        if (length + 1 + segment.len > buffer.len) return null;

        buffer[length] = '.';
        @memcpy(buffer[length + 1 ..][0..segment.len], segment);
        length += 1 + segment.len;
        expect_dot = true;
    }

    const first = head orelse return null;
    if (!expect_dot) return null;

    return .{ .head = first, .tail = buffer[0..length] };
}

fn python_is_void_or_exempt_name(context: *const Context, name: []const u8) bool {
    const conventions = context.conventions;

    assert(context.front.language == .python);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_listed(conventions.call_void_names, name)) return true;
    if (scan.word_listed(conventions.call_exempt_names, name)) return true;

    const builtin = python_builtin_leaf(name) orelse return false;
    if (scan.word_listed(conventions.call_void_names, builtin)) return true;
    return scan.word_listed(conventions.call_exempt_names, builtin);
}

fn python_value_name_discard(context: *const Context, name: []const u8, awaited: bool) Discard {
    assert(context.front.language == .python);
    assert(name.len <= std.math.maxInt(u32));

    if (!python_is_value_name(context, name)) return .none;

    const leaf = python_builtin_leaf(name) orelse name;
    if (scan.word_in(&python_lazy_value_names, leaf)) return .unfixed;

    if (!awaited) {
        if (std.mem.eql(u8, leaf, "anext")) return .unfixed;
    }

    return .value;
}

fn python_is_value_name(context: *const Context, name: []const u8) bool {
    const conventions = context.conventions;

    assert(context.front.language == .python);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_listed(conventions.call_value_names, name)) return true;
    if (scan.word_in(&python_extra_value_names, name)) return true;

    const builtin = python_builtin_leaf(name) orelse return false;
    return scan.word_listed(conventions.call_value_names, builtin);
}

fn python_builtin_leaf(name: []const u8) ?[]const u8 {
    assert(name.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, name, python_builtins_prefix)) return null;

    const leaf = name[python_builtins_prefix.len..];
    if (leaf.len == 0) return null;
    if (std.mem.findScalar(u8, leaf, '.') != null) return null;

    assert(leaf.len < name.len);

    return leaf;
}

fn python_matches_void_or_exempt(
    context: *const Context,
    options: *const struct { head: []const u8, imported: ?[]const u8, name: []const u8 },
) bool {
    assert(options.name.len <= std.math.maxInt(u32));
    assert(options.head.len > 0);
    if (options.imported) |qualified| assert(qualified.len <= std.math.maxInt(u32));

    if (std.mem.findScalar(u8, options.name, '.') != null) {
        if (python_is_void_or_exempt_name(context, options.name)) return true;
    }

    if (std.mem.findScalar(u8, options.head, '.') != null) {
        if (python_is_void_or_exempt_name(context, options.head)) return true;
    }

    if (options.imported) |qualified| {
        if (python_is_void_or_exempt_name(context, qualified)) return true;
    }

    return false;
}

fn python_matches_value_name(
    context: *const Context,
    options: *const struct {
        awaited: bool,
        head: []const u8,
        imported: ?[]const u8,
        name: []const u8,
    },
) Discard {
    assert(options.name.len <= std.math.maxInt(u32));
    assert(options.head.len > 0);
    if (options.imported) |qualified| assert(qualified.len <= std.math.maxInt(u32));

    if (options.imported) |qualified| {
        return python_value_name_discard(context, qualified, options.awaited);
    }

    if (std.mem.findScalar(u8, options.name, '.') != null) {
        const matched = python_value_name_discard(context, options.name, options.awaited);
        if (matched != .none) return matched;
    }

    if (std.mem.findScalar(u8, options.head, '.') != null) {
        const matched = python_value_name_discard(context, options.head, options.awaited);
        if (matched != .none) return matched;
    }

    return .none;
}

fn python_node_returns_a_value(context: *const Context, node: u32, awaited: bool) Discard {
    assert(context.front.language == .python);
    assert(node <= context.front.node_count());

    if (node >= context.front.node_count()) return .none;

    const view = context.view(node);
    const held = view.as_function() orelse return .none;
    const unawaited_async = !awaited and held.is_async();

    if (unawaited_async) return .unfixed;
    if (python_iterators.function_yields(context, view)) return .unfixed;

    const function = context.tables.function_at(node) orelse return .none;

    return if (python_function_returns_a_value(context, function)) .value else .none;
}

fn python_function_returns_a_value(context: *const Context, function: *const CallsFunction) bool {
    assert(context.front.language == .python);
    assert(function.node < context.front.node_count());

    if (!support.function_returns_a_value(context, function)) return false;

    const held = context.view(function.node).as_function() orelse return true;
    const span = support.returns_span(context, held) orelse return true;

    return !python_annotation_returns_nothing(context, span);
}

fn python_annotation_returns_nothing(context: *const Context, span: Span) bool {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    const raw = scan.trim_ascii(context.span_text(span));
    if (raw.len == 0) return false;

    const unwrapped = python_unquote_annotation(raw);
    if (unwrapped.len == 0) return false;
    if (scan.word_in(&python_void_return_types, unwrapped)) return true;

    var buffer: [import_path_max]u8 = undefined;
    const qualified = python_annotation_import_name(context, span, unwrapped, &buffer) orelse
        return false;

    return scan.word_in(&python_void_return_types, qualified);
}

fn python_unquote_annotation(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);

    for (0..group_depth_max) |_| {
        const before = text.len;

        if (python_strip_quotes(text)) |inner| {
            text = scan.trim_ascii(inner);
        } else if (python_strip_parens(text)) |inner| {
            text = scan.trim_ascii(inner);
        } else {}

        if (text.len == before) break;
    }

    assert(text.len <= raw.len);

    return text;
}

fn python_strip_quotes(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return null;

    const quote = text[0];

    switch (quote) {
        '"', '\'' => {},
        else => return null,
    }

    if (text[text.len - 1] != quote) return null;

    if (text.len >= 6) {
        const triple = text[1] == quote and text[2] == quote and
            text[text.len - 2] == quote and text[text.len - 3] == quote;

        if (triple) {
            const inner = text[3 .. text.len - 3];
            const needle: [3]u8 = @splat(quote);
            if (std.mem.find(u8, inner, &needle) != null) return null;

            assert(inner.len + 6 == text.len);

            return inner;
        }
    }

    const inner = text[1 .. text.len - 1];
    if (std.mem.findScalar(u8, inner, quote) != null) return null;

    assert(inner.len + 2 == text.len);

    return inner;
}

fn python_strip_parens(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return null;
    if (text[0] != '(') return null;
    if (text[text.len - 1] != ')') return null;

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
            ')', ']', '}' => {
                if (depth == 0) return null;

                depth -= 1;

                if (depth == 0) {
                    if (index + 1 != text.len) return null;
                    return text[1 .. text.len - 1];
                }
            },
            else => {},
        }
    }

    return null;
}

fn python_annotation_import_name(
    context: *const Context,
    span: Span,
    unwrapped: []const u8,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);
    assert(unwrapped.len > 0);

    const dot = std.mem.findScalar(u8, unwrapped, '.');
    const head = if (dot) |at| scan.trim_ascii(unwrapped[0..at]) else unwrapped;
    if (head.len == 0) return null;

    var tail_buffer: [import_path_max]u8 = undefined;
    var tail_length: usize = 0;

    if (dot) |at| {
        const rest = scan.trim_ascii(unwrapped[at + 1 ..]);
        if (rest.len == 0) return null;
        if (rest.len + 1 > tail_buffer.len) return null;

        tail_buffer[0] = '.';
        @memcpy(tail_buffer[1..][0..rest.len], rest);
        tail_length = 1 + rest.len;
    }

    const tail = tail_buffer[0..tail_length];

    for (context.tokens_in(span)) |token| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), head)) return null;

        const binding_index = binding_index_at(context, token.span()) orelse return null;
        const binding = context.front.bindings().at(binding_index);
        if (binding.class != .import) return null;
        return python_import_qualified_name(context, binding.node, tail, buffer);
    }

    const binding_index = python_module_import_binding(context, head) orelse return null;
    const binding = context.front.bindings().at(binding_index);

    return python_import_qualified_name(context, binding.node, tail, buffer);
}

fn python_module_import_binding(context: *const Context, name: []const u8) ?u32 {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(name.len > 0);

    var pending = bindings.binding_newest(0, &.{ .name = name, .source = context.source });

    for (0..bindings.count()) |_| {
        const index = pending orelse return null;
        const binding = bindings.at(index);
        const is_the_same = std.mem.eql(u8, context.span_text(binding.name), name);

        if (is_the_same) return if (binding.class == .import) index else null;

        pending = bindings.binding_older(index, &.{ .name = name, .source = context.source });
    }

    return null;
}

fn python_receiver_import_name(
    context: *const Context,
    spelled: View,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(spelled.span().end() <= context.source.len);

    var buffer_path: [import_path_max]u8 = undefined;
    const path = python_dotted_path(context, spelled.span(), &buffer_path) orelse
        return null;

    if (path.tail.len == 0) return null;

    const binding_start = binding_index_at(context, path.head.span()) orelse return null;
    const bindings = context.front.bindings();
    var current = binding_start;
    var tail_buffer: [import_path_max]u8 = undefined;
    var tail_start: usize = import_path_max;

    if (!prepend_tail(&tail_buffer, &tail_start, path.tail)) return null;

    for (0..alias_depth_max) |_| {
        const binding = bindings.at(current);

        switch (binding.class) {
            .import => return python_import_qualified_name(
                context,
                binding.node,
                tail_buffer[tail_start..],
                buffer,
            ),
            .local, .constant => {
                const value = python_bound_value(context, binding.node) orelse return null;
                var part_buffer: [import_path_max]u8 = undefined;
                const dotted = python_dotted_path(context, value.span(), &part_buffer) orelse
                    return null;

                if (!prepend_tail(&tail_buffer, &tail_start, dotted.tail)) return null;

                const binding_next = binding_index_at(context, dotted.head.span()) orelse
                    return null;
                if (binding_next == current) return null;

                current = binding_next;
            },
            else => return null,
        }
    }

    return null;
}

fn python_import_qualified_name(
    context: *const Context,
    node_index: u32,
    suffix: []const u8,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(suffix.len <= buffer.len);

    if (node_index >= context.front.node_count()) return null;

    const alias_view = switch (context.view(node_index)) {
        .python => |held| held,
        else => return null,
    };

    if (alias_view.kind() != .alias) return null;

    const alias = alias_view.as_alias() orelse return null;
    const import_view = alias_view.parent() orelse return null;
    const import = import_view.as_import() orelse return null;
    if (import.level() > 0) return null;

    var length: u32 = 0;

    if (import_view.kind() == .import_from) {
        if (!python_append_module_segments(context.source, import_view, buffer, &length)) {
            return null;
        }
    }

    const root_only = import_view.kind() == .import and alias.asname_token() == null;

    if (!python_append_alias_segments(
        context.source,
        alias_view,
        alias.asname_token(),
        root_only,
        buffer,
        &length,
    )) return null;

    if (length == 0) return null;
    if (suffix.len > buffer.len - @as(usize, length)) return null;

    @memcpy(buffer[length..][0..suffix.len], suffix);
    length += @intCast(suffix.len);

    return buffer[0..length];
}

fn python_append_module_segments(
    source: []const u8,
    import_view: scylla.python.View,
    buffer: *[import_path_max]u8,
    length: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(length.* <= buffer.len);
    assert(import_view.kind() == .import_from);

    var positions = import_view.positions();
    var started = false;

    for (0..import_view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = import_view.token_kind(position);
        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;
            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;

        const text = import_view.token_at(position).text(source);
        if (!append_dotted(buffer, length, text)) return false;
    }

    return true;
}

fn python_append_alias_segments(
    source: []const u8,
    alias_view: scylla.python.View,
    asname: ?u32,
    root_only: bool,
    buffer: *[import_path_max]u8,
    length: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(length.* <= buffer.len);
    assert(alias_view.kind() == .alias);

    var identifiers = alias_view.positions_of(.identifier);

    for (0..alias_view.raw.len + 1) |_| {
        const position = identifiers.next() orelse break;

        if (asname) |held| {
            if (position >= held) break;
        }

        const text = alias_view.token_at(position).text(source);
        if (!append_dotted(buffer, length, text)) return false;
        if (root_only) break;
    }

    return true;
}

fn append_dotted(buffer: *[import_path_max]u8, length: *u32, segment: []const u8) bool {
    assert(length.* <= buffer.len);
    assert(segment.len > 0);

    const separator: u32 = @intFromBool(length.* > 0);
    const needed = @as(usize, separator) + segment.len;
    if (needed > buffer.len - @as(usize, length.*)) return false;

    if (separator == 1) {
        buffer[length.*] = '.';
        length.* += 1;
    }

    @memcpy(buffer[length.*..][0..segment.len], segment);
    length.* += @intCast(segment.len);

    return true;
}

fn python_receiver_is_void_writer(
    context: *const Context,
    options: *const struct { call: View, receiver: View },
) bool {
    assert(context.front.language == .python);
    assert(options.call.category() == .call);
    assert(options.receiver.span().end() <= context.source.len);

    if (context.tables.receiver_type_of(&.{
        .node = options.call,
        .receiver = options.receiver,
    })) |owner| {
        if (python_type_is_void_writer(context, leaf_of(owner))) return true;
    }

    if (python_super_class(context, options.receiver)) |class_def| {
        return python_bases_are_void_writers(context, class_def);
    }

    if (options.receiver.as_call()) |receiver_call| {
        if (receiver_call.name_token()) |named| {
            if (python_token_names_void_writer(context, context.front_token(named))) return true;
        }
    }

    const tokens = context.tokens_in(options.receiver.span());
    if (tokens.len != 1) return false;
    if (tokens[0].kind != .identifier) return false;

    const binding_index = binding_index_at(context, tokens[0].span()) orelse return false;
    const binding = context.front.bindings().at(binding_index);
    if (binding.node >= context.front.node_count()) return false;

    const declaration_node = context.view(binding.node).declaring_of();

    if (declaration_node.type_of()) |annotation| {
        if (python_annotation_names_void_writer(context, annotation.span())) return true;
    }

    const declaration = declaration_node.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;

    if (python_super_class(context, value)) |class_def| {
        return python_bases_are_void_writers(context, class_def);
    }

    const value_call = value.as_call() orelse return false;
    const named = value_call.name_token() orelse return false;

    return python_token_names_void_writer(context, context.front_token(named));
}

fn python_annotation_names_void_writer(context: *const Context, span: Span) bool {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    for (context.tokens_in(span)) |token| {
        if (token.kind != .identifier) continue;
        if (python_token_names_void_writer(context, token)) return true;
    }

    return false;
}

fn python_token_names_void_writer(context: *const Context, token: Token) bool {
    assert(context.front.language == .python);
    assert(token.end() <= context.source.len);

    if (python_token_is_listed_void_writer(context, token)) return true;
    return python_type_is_void_writer(context, context.text(token));
}

fn python_token_is_listed_void_writer(context: *const Context, token: Token) bool {
    assert(context.front.language == .python);
    assert(token.end() <= context.source.len);

    if (scan.word_in(&python_void_write_types, context.text(token))) return true;

    const binding_index = binding_index_at(context, token.span()) orelse return false;
    const binding = context.front.bindings().at(binding_index);
    if (binding.class != .import) return false;

    var buffer: [import_path_max]u8 = undefined;
    const qualified = python_import_qualified_name(context, binding.node, "", &buffer) orelse
        return false;

    return scan.word_in(&python_void_write_types, leaf_of(qualified));
}

fn python_type_is_void_writer(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .python);
    assert(name.len <= context.source.len);

    if (name.len == 0) return false;
    if (scan.word_in(&python_void_write_types, name)) return true;

    var lineage: PythonLineage = .empty;

    lineage.push(&.{ .is_listed = false, .name = name });

    return python_lineage_is_void_writer(context, &lineage);
}

fn python_bases_are_void_writers(
    context: *const Context,
    class_def: scylla.python.ClassDef,
) bool {
    assert(context.front.language == .python);
    assert(class_def.view.index() < context.front.node_count());

    var lineage: PythonLineage = .empty;

    python_lineage_extend(context, &lineage, class_def);

    return python_lineage_is_void_writer(context, &lineage);
}

fn python_lineage_is_void_writer(context: *const Context, lineage: *PythonLineage) bool {
    assert(context.front.language == .python);
    assert(lineage.count <= python_response_base_max);

    for (0..python_response_base_max) |index| {
        if (index >= lineage.count) return false;

        const current = lineage.items[index];
        if (current.is_listed) return true;

        if (context.tables.method_of(&.{ .held = current.name, .name = "write" })) |function| {
            return callee_returns_a_value(context, function, false) == .none;
        }

        const class_def = python_class_by_name(context, current.name) orelse continue;

        python_lineage_extend(context, lineage, class_def);
    }

    return false;
}

fn python_lineage_extend(
    context: *const Context,
    lineage: *PythonLineage,
    class_def: scylla.python.ClassDef,
) void {
    assert(context.front.language == .python);
    assert(lineage.count <= python_response_base_max);

    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const base = (bases.next() orelse break).unwrap_parenthesized();
        const token = python_base_leaf_token(context, base) orelse continue;

        lineage.push(&.{
            .is_listed = python_token_is_listed_void_writer(context, token),
            .name = context.text(token),
        });
    }
}

fn python_super_class(context: *const Context, held: View) ?scylla.python.ClassDef {
    assert(context.front.language == .python);
    assert(held.span().end() <= context.source.len);

    const call = held.python.unwrap_parenthesized().as_call() orelse return null;
    const callee = call.callee() orelse return null;
    if (callee.kind() != .name_node) return null;
    if (!std.mem.eql(u8, callee.text(context.source), "super")) return null;

    var arguments = call.arguments();

    if (arguments.next()) |argument| {
        const token = python_base_leaf_token(context, argument) orelse return null;
        return python_class_by_name(context, context.text(token));
    }

    var ancestors = held.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return null;
        if (ancestor.category() == .@"struct") return ancestor.python.as_class();
    }

    return null;
}

fn python_class_by_name(context: *const Context, name: []const u8) ?scylla.python.ClassDef {
    assert(context.front.language == .python);
    assert(name.len > 0);

    var classes = context.nodes().nodes_of(&.{ .category = .@"struct", .name = name });

    for (0..context.front.nodes_of(.@"struct").len) |_| {
        const class_view = (classes.next() orelse break).python;
        const class_def = class_view.as_class() orelse continue;
        const token = class_def.name_token() orelse continue;
        if (std.mem.eql(u8, class_view.token_at(token).text(context.source), name)) {
            return class_def;
        }
    }

    return null;
}

fn python_base_leaf_token(context: *const Context, base: scylla.python.View) ?Token {
    assert(context.front.language == .python);
    assert(base.index() < context.front.node_count());

    var current = base;

    for (0..python_response_base_max) |_| {
        if (current.kind() == .subscript) {
            current = (current.child_first() orelse return null).unwrap_parenthesized();

            continue;
        }

        break;
    }

    if (current.kind() == .name_node) {
        const token = current.token_first(.identifier) orelse return null;
        return current.token_at(token);
    }

    if (current.kind() != .attribute) return null;

    var identifiers = current.positions_of(.identifier);
    var last: ?u32 = null;

    for (0..identifiers.remaining) |_| last = identifiers.next() orelse break;

    return current.token_at(last orelse return null);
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

fn owned_value(context: *const Context, call: View, method: []const u8, awaited: bool) ?Discard {
    assert(call.category() == .call);
    assert(method.len <= context.source.len);

    const held = call.as_call() orelse return null;
    const receiver = held.receiver() orelse return null;

    const owner = context.tables.receiver_type_of(&.{
        .node = call,
        .receiver = receiver,
    });

    if (owner) |resolved| {
        if (context.tables.method_of(&.{ .held = resolved, .name = method })) |function| {
            return callee_returns_a_value(context, function, awaited);
        }
    }

    const resolved = owner orelse return null;

    if (member_value(context, &.{ .method = method, .owner = resolved })) |value| {
        return if (value) .value else .none;
    }

    if (context.tables.function_of(method) == null) return null;

    const itself = scan.word_in(&itself_names, context.span_text(receiver.span()));

    if (!itself) {
        if (!declares_a_type(context, resolved)) return null;
    }

    return agreed_value(context, method, .owned, awaited);
}

fn member_value(
    context: *const Context,
    options: *const struct { method: []const u8, owner: []const u8 },
) ?bool {
    assert(options.method.len <= context.source.len);
    assert(options.owner.len <= context.source.len);

    if (options.method.len == 0) return null;

    const signature = safety.member_signature_of(context, &.{
        .callee = options.method,
        .owner = options.owner,
    }) orelse return null;

    const result = safety.signature_result(signature) orelse return false;

    return scylla.Calls.is_value(context.span_text(result.span()));
}

fn declares_a_type(context: *const Context, owner: []const u8) bool {
    const bindings = context.front.bindings();

    assert(owner.len <= context.source.len);

    if (owner.len == 0) return false;

    var namesakes = context.names().bindings_named(owner);

    for (0..bindings.count()) |_| {
        const binding = bindings.at(namesakes.next() orelse return false);
        if (binding.class != .type) continue;
        if (std.mem.eql(u8, binding.name.text(context.source), owner)) return true;
    }

    return false;
}

fn agreed_value(
    context: *const Context,
    name: []const u8,
    ownership: Ownership,
    awaited: bool,
) ?Discard {
    var held: ?Discard = null;

    assert(name.len <= context.source.len);

    if (context.tables.function_of(name) == null) return null;

    for (context.tables.rows_named(name)) |row| {
        const function = &context.tables.functions()[row];

        if (ownership == .owned) {
            if (function.container == null) continue;
        }

        if (!std.mem.eql(u8, function.name.text(context.source), name)) continue;

        const value = callee_returns_a_value(context, function, awaited);

        if (held) |seen| {
            if ((seen != .none) != (value != .none)) return null;

            if (seen == .value) {
                if (value == .unfixed) held = .unfixed;
            }
        } else {
            held = value;
        }
    }

    return held;
}

fn callee_returns_a_value(
    context: *const Context,
    function: *const CallsFunction,
    awaited: bool,
) Discard {
    assert(function.node < context.front.node_count());

    if (context.front.language == .python) {
        const view = context.view(function.node);
        const held = view.as_function() orelse return .none;
        const unawaited_async = !awaited and held.is_async();

        if (unawaited_async) return .unfixed;
        if (python_iterators.function_yields(context, view)) return .unfixed;
        return if (python_function_returns_a_value(context, function)) .value else .none;
    }

    if (is_script(context.front.language)) {
        return if (javascript_callee_returns_a_value(context, function, awaited)) .value else .none;
    }

    if (!support.function_returns_a_value(context, function)) return .none;
    if (context.front.language != .zig) return .value;

    const held = context.view(function.node).as_function() orelse return .value;
    const span = support.returns_span(context, held) orelse return .value;

    return if (zig_type_holds_a_value(context, span)) .value else .none;
}

fn zig_type_holds_a_value(context: *const Context, spelled: Span) bool {
    assert(context.front.language == .zig);
    assert(spelled.end() <= context.source.len);

    var tokens = context.tokens_in(spelled);

    for (0..alias_depth_max) |_| {
        tokens = ungrouped(context, tokens);
        if (tokens.len == 0) return false;

        if (zig_error_union_payload(tokens)) |payload| {
            tokens = payload;
            continue;
        }

        const last = tokens[tokens.len - 1];
        const text = context.source[tokens[0].offset..last.end()];
        if (!scylla.Calls.is_value(text)) return false;
        if (std.mem.eql(u8, context.text(tokens[0]), type_of_builtin)) return false;

        if (tokens.len > 1) return zig_is_concrete_value_type(context, tokens);
        if (zig_is_primitive_value(context.text(tokens[0]))) return true;
        if (tokens[0].kind != .identifier) return false;

        const declaring = context.declaration_of(tokens[0].offset) orelse return false;
        if (declaring.category() == .parameters) return false;

        const declaration = declaring.as_declaration() orelse return false;
        const value = declaration.value() orelse return false;

        tokens = context.tokens_in(value.span());
    }

    return false;
}

fn zig_error_union_payload(tokens: []const Token) ?[]const Token {
    assert(tokens.len > 0);
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.bang)) return tokens[index + 1 ..];
    }

    return null;
}

fn zig_is_primitive_value(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (scan.word_in(&zig_primitive_types, text)) return true;
    if (text.len < 2) return false;

    switch (text[0]) {
        'i', 'u' => {},
        else => return false,
    }

    for (text[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

fn zig_is_concrete_value_type(context: *const Context, tokens: []const Token) bool {
    assert(context.front.language == .zig);
    assert(tokens.len > 1);

    const first = tokens[0];

    if (first.is_punctuation(.star)) return true;
    if (first.is_punctuation(.bracket_open)) return true;
    return scan.word_in(&zig_concrete_prefixes, context.text(first));
}

fn ungrouped(context: *const Context, spelled: []const Token) []const Token {
    assert(spelled.len <= context.tokens.len);

    var tokens = spelled;

    for (0..group_depth_max) |_| {
        if (tokens.len < 2) break;
        if (!tokens[0].is_punctuation(.paren_open)) break;

        const open = context.lexer_index_at(tokens[0].offset) orelse break;
        const close = context.pairs.partner_of(open) orelse break;
        if (context.tokens[close].offset != tokens[tokens.len - 1].offset) break;

        tokens = tokens[1 .. tokens.len - 1];
    }

    assert(tokens.len <= spelled.len);

    return tokens;
}

fn discards_nothing(
    context: *const Context,
    call: View,
    callee: *const Callee,
    awaited: bool,
) bool {
    const conventions = context.conventions;

    assert(call.category() == .call);
    assert(callee.name.len <= context.source.len);
    assert(callee.method.len <= callee.name.len);

    if (scan.word_listed(conventions.call_void_names, callee.name)) return true;
    if (scan.word_listed(conventions.call_void_methods, callee.method)) return true;
    if (scan.word_listed(conventions.call_checked_methods, callee.method)) return true;
    if (scan.word_listed(conventions.call_exempt_names, callee.name)) return true;

    const held = call.as_call() orelse return false;
    if (held.receiver() != null) return false;

    const function = context.tables.function_of(callee.name) orelse return false;
    return callee_returns_a_value(context, function, awaited) == .none;
}

fn names_a_local(context: *const Context, options: struct { call: View, spelled: View }) bool {
    assert(options.call.span().end() <= context.source.len);
    assert(options.call.category() == .call);
    assert(options.spelled.span().end() <= context.source.len);

    const held = options.call.as_call() orelse return false;
    const receiver = held.receiver() orelse return true;
    if (context.front.language == .zig) return false;

    const span = receiver.span();

    if (span.offset != options.spelled.span().offset) return true;
    if (span.length != options.spelled.span().length) return true;

    assert(span.end() <= context.source.len);

    return scan.word_listed(context.conventions.receiver_names, context.span_text(span));
}

fn returns_a_value(
    context: *const Context,
    call: View,
    callee: *const Callee,
    options: struct { awaited: bool, local: bool },
) Discard {
    const conventions = context.conventions;

    assert(call.category() == .call);
    assert(callee.method.len <= callee.name.len);

    if (options.local) {
        if (agreed_value(context, callee.name, .any, options.awaited)) |agreed| {
            if (agreed != .none) return agreed;
        }
    }

    const head = qualified_head(context, &.{ .call = call, .spelled = callee.spelled });

    if (scan.word_listed(conventions.call_value_names, callee.name)) return .value;
    if (scan.word_listed(conventions.call_value_names, head)) return .value;

    if (context.front.language == .odin) {
        var buffer: [safety.import_path_max]u8 = undefined;

        if (safety.import_fact_qualified_name(
            context,
            &.{ .separator = ".", .written = callee.name },
            &buffer,
        )) |resolved| {
            if (scan.word_listed(conventions.call_value_names, resolved)) return .value;
        }
    }

    if (scan.word_listed(conventions.call_value_methods, callee.method)) return .value;

    if (conventions.call_value_methods_niladic.len == 0) return .none;
    if (!scan.word_listed(conventions.call_value_methods_niladic, callee.method)) return .none;
    return if (arguments_are_empty(context, call)) .value else .none;
}

fn qualified_head(
    context: *const Context,
    options: *const struct { call: View, spelled: View },
) []const u8 {
    assert(options.call.span().end() <= context.source.len);
    assert(options.call.category() == .call);
    assert(options.spelled.span().end() <= options.call.span().end());

    const head = safety.call_head(context, options.call.span());

    if (context.front.language == .python) {
        if (head.end() < options.spelled.span().end()) return "";
    }

    const tokens = context.tokens;
    var first = safety.span_start(context, head);

    assert(tokens.len > 0);
    assert(head.offset == options.call.span().offset);

    for (0..safety.call_head_max) |_| {
        if (first < 2) break;
        if (!tokens[first - 1].is_punctuation(.dot)) break;
        if (tokens[first - 2].kind != .identifier) break;

        first -= 2;
    }

    const start = tokens[@min(first, tokens.len - 1)].offset;
    if (start > head.end()) return "";
    return scan.trim_ascii(context.source[start..head.end()]);
}

fn arguments_are_empty(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    var positions = call.positions();

    const offset = for (0..positions.remaining) |_| {
        const position = positions.next() orelse return false;
        const token = call.token_at(position);
        if (token.is_punctuation(.paren_open)) break token.offset;
    } else return false;

    const index = safety.span_start(context, .{ .offset = offset, .length = 0 });

    assert(index <= context.tokens.len);

    if (index + 1 >= context.tokens.len) return false;
    return context.tokens[index + 1].is_punctuation(.paren_close);
}

fn value_count(context: *const Context, call: View, name: []const u8) u32 {
    assert(call.category() == .call);
    assert(name.len > 0);

    if (context.front.language == .zig) {
        if (returns_an_error_union(context, leaf_of(name))) return 0;
    }

    if (!context.grammar.discard_names_each_value) return 1;

    const held = call.as_call() orelse return 0;

    if (held.receiver() == null) {
        const counted = local_value_count(context, name);
        if (counted > 0) return counted;
    }

    const conventions = context.conventions;
    var buffer: [safety.import_path_max]u8 = undefined;

    const lookup = if (scan.word_listed(conventions.call_value_names, name))
        name
    else if (context.front.language == .odin)
        safety.import_fact_qualified_name(
            context,
            &.{ .separator = ".", .written = name },
            &buffer,
        ) orelse return 0
    else
        return 0;

    if (!scan.word_listed(conventions.call_value_names, lookup)) return 0;
    if (scan.word_listed(conventions.call_value_names_paired, lookup)) return 2;
    return 1;
}

fn returns_an_error_union(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .zig);
    assert(name.len <= context.source.len);

    if (name.len == 0) return false;

    for (context.tables.rows_named(name)) |row| {
        const function = &context.tables.functions()[row];
        if (!std.mem.eql(u8, function.name.text(context.source), name)) continue;

        const held = context.view(function.node).as_function() orelse continue;
        const span = support.returns_span(context, held) orelse continue;

        for (context.tokens_in(span)) |token| {
            if (token.is_punctuation(.bang)) return true;
        }
    }

    return false;
}

fn local_value_count(context: *const Context, name: []const u8) u32 {
    var counted: u32 = 0;

    assert(name.len > 0);

    for (context.tables.rows_named(name)) |row| {
        const function = &context.tables.functions()[row];
        if (!std.mem.eql(u8, function.name.text(context.source), name)) continue;

        const held = signature_value_count(context, function);
        if (held == 0) return 0;

        if (counted > 0) {
            if (counted != held) return 0;
        }

        counted = held;
    }

    assert(counted <= value_count_max);

    return counted;
}

fn signature_value_count(context: *const Context, function: *const CallsFunction) u32 {
    const held = context.view(function.node).as_function() orelse return 0;
    const span = support.returns_span(context, held) orelse return 0;
    const spelled = scan.trim_ascii(span.text(context.source));

    assert(span.end() <= context.source.len);

    if (spelled.len == 0) return 0;
    if (spelled[0] != '(') return 1;
    return grouped_value_count(spelled);
}

fn grouped_value_count(spelled: []const u8) u32 {
    var depth: u32 = 0;
    var counted: u32 = 1;

    assert(spelled.len > 0);
    assert(spelled[0] == '(');

    for (spelled, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return 0;

                depth -= 1;

                if (depth == 0) {
                    if (index + 1 < spelled.len) return 1;
                }
            },
            ',' => {
                if (depth == 1) counted += 1;
            },
            else => {},
        }
    }

    if (depth > 0) return 0;
    if (counted > value_count_max) return 0;

    assert(counted <= spelled.len);

    return counted;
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

test "a bare call reaches no method of the same name" {
    const source = "struct Command;\n\nimpl Command {\n" ++
        "    fn write_help(&mut self) -> u32 {\n        1\n    }\n\n" ++
        "    fn print(&mut self) {\n        write_help(self);\n        self.write_help();\n" ++
        "    }\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a discarded rust insert is reported" {
    const source = "fn run(map: &mut std::collections::HashMap<u32, u32>) {\n    " ++
        "map.insert(1, 2);\n}\n";

    try expect_count(.rust, source, 1);
}

test "a discarded go print is reported and a cast one is quiet" {
    const source = "package p\n\nimport \"fmt\"\n\nfunc run(s string) {\n\tfmt.Println(s)\n" ++
        "\t_ = fmt.Println(s)\n}\n";

    try expect_count(.go, source, 1);
}

test "a discarded python builtin is reported" {
    try expect_count(.python, "def run(items):\n    len(items)\n    items.pop()\n", 2);
}

test "a call of a value another call returns has no callee to read" {
    try expect_count(.python, "def f(data, name):\n    getattr(data, name)()\n", 0);
    try expect_count(.python, "def f(data):\n    sorted(data)\n", 1);
}

test "a discarded odin package call is reported" {
    const source = "package p\n\nrun :: proc(s: string) {\n    strings.trim_space(s)\n}\n";

    try expect_count(.odin, source, 1);
}

test "a constructor statement reads its own name" {
    const source = "fn work() {\n    Reader::new();\n}\n\nfn new() -> u32 {\n    return 1;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a propagated call is not discarded" {
    const source = "fn work() -> u32 {\n    step()?;\n    return 1;\n}\n\nfn step() -> u32 " ++
        "{\n    return 1;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a discarded local call is reported" {
    const source = "fn work() {\n    step();\n}\n\nfn step() -> u32 {\n    return 1;\n}\n";

    try expect_count(.rust, source, 1);
}

test "a zig function whose calling convention precedes void returns nothing" {
    const source = "fn write(value: u32) callconv(.c) void {\n    _ = value;\n}\n\n" ++
        "fn place(value: u32) align(4) callconv(.c) void {\n    _ = value;\n}\n\n" ++
        "pub fn run() void {\n    write(1);\n    place(2);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig function whose calling convention precedes a value still returns it" {
    const source = "fn read(value: u32) callconv(.c) u32 {\n    return value;\n}\n\n" ++
        "pub fn run() void {\n    read(1);\n}\n";

    try expect_count(.zig, source, 1);
}

test "a discarded javascript value method is reported" {
    try expect_count(.javascript, "function run(values) {\n    values.join(\",\");\n}\n", 1);
}

test "a returned javascript value method is quiet" {
    const source = "function run(values) {\n    return values.join(\",\");\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a discarded typescript value method is reported" {
    const source = "function run(values: string[]) {\n    values.join(\",\");\n}\n";

    try expect_count(.typescript, source, 1);
}

test "a javascript function returning undefined is not a value" {
    const source = "function nothing() {\n    return undefined;\n}\n\nfunction run() {\n    " ++
        "nothing();\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a javascript function returning null is a value" {
    const source = "function nulled() {\n    return null;\n}\n\nfunction run() {\n    " ++
        "nulled();\n}\n";

    try expect_count(.javascript, source, 1);
}

test "a typescript function spelling void is not a value" {
    const source = "function voided(): void {\n    return;\n}\n\nfunction run() {\n    " ++
        "voided();\n}\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a discarded return gains the discard prefix" {
    const python = "def read() -> int:\n    return 1\n\ndef main() -> None:\n    read()\n";
    const expected = "def read() -> int:\n    return 1\n\ndef main() -> None:\n    _ = read()\n";

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = expected, .source = python },
        .unsafe,
    );
}

test "a rust discarded return gains a binding" {
    const source = "fn read() -> u32 {\n    return 1;\n}\n\nfn main() {\n    read();\n}\n";

    const expected = "fn read() -> u32 {\n    return 1;\n}\n\nfn main() {\n    " ++
        "let _ = read();\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .unsafe);
}

test "a call of a function that never returns discards no value" {
    const odin = "package p\n\nfail :: proc() -> ! {\n\tpanic(\"stop\")\n}\n\n" ++
        "one :: proc() -> int {\n\treturn 1\n}\n\nrun :: proc() {\n\tfail()\n\tone()\n}\n";

    const rust = "fn fail() -> ! {\n    panic!(\"stop\");\n}\n\nfn one() -> u32 {\n" ++
        "    return 1;\n}\n\nfn run() {\n    fail();\n    one();\n}\n";

    const python = "from typing import NoReturn\n\n\ndef fail() -> NoReturn:\n" ++
        "    raise SystemExit(1)\n\n\ndef one() -> int:\n    return 1\n\n\n" ++
        "def run() -> None:\n    fail()\n    one()\n";

    try expect_count(.odin, odin, 1);
    try expect_count(.rust, rust, 1);
    try expect_count(.python, python, 1);
}

test "a go discard names each value the callee returns" {
    const source = "package p\n\nimport \"fmt\"\n\nfunc pair() (int, error) {\n" ++
        "\treturn 1, nil\n}\n\nfunc one() int {\n\treturn 1\n}\n\nfunc run(s string) {\n" ++
        "\tpair()\n\tone()\n\tfmt.Println(s)\n}\n";

    const expected = "package p\n\nimport \"fmt\"\n\nfunc pair() (int, error) {\n" ++
        "\treturn 1, nil\n}\n\nfunc one() int {\n\treturn 1\n}\n\nfunc run(s string) {\n" ++
        "\t_, _ = pair()\n\t_ = one()\n\t_, _ = fmt.Println(s)\n}\n";

    try testing.expect_fixed(@This(), .go, &.{ .expected = expected, .source = source }, .unsafe);
}

test "an odin discard names each value the callee returns" {
    const source = "package p\n\npair :: proc() -> (int, bool) {\n\treturn 1, true\n}\n\n" ++
        "named :: proc() -> (n: int, ok: bool) {\n\treturn 1, true\n}\n\n" ++
        "one :: proc() -> (n: int) {\n\treturn 1\n}\n\n" ++
        "run :: proc() {\n\tpair()\n\tnamed()\n\tone()\n}\n";

    const expected = "package p\n\npair :: proc() -> (int, bool) {\n\treturn 1, true\n}\n\n" ++
        "named :: proc() -> (n: int, ok: bool) {\n\treturn 1, true\n}\n\n" ++
        "one :: proc() -> (n: int) {\n\treturn 1\n}\n\n" ++
        "run :: proc() {\n\t_, _ = pair()\n\t_, _ = named()\n\t_ = one()\n}\n";

    try testing.expect_fixed(@This(), .odin, &.{ .expected = expected, .source = source }, .unsafe);
}

test "a go discard is judged by the result list whatever type it spells" {
    const source =
        \\package p
        \\
        \\func slice(x int) []int { return nil }
        \\
        \\func generic[T any](x T) []T { return nil }
        \\
        \\func quiet[T any](x T) {}
        \\
        \\type S struct{}
        \\
        \\func (s *S) method(x int, more ...int) []int { return nil }
        \\
        \\func use(s *S) {
        \\    slice(1)
        \\    generic(1)
        \\    quiet(1)
        \\    s.method(1)
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{ .{ 14, 5 }, .{ 15, 5 }, .{ 17, 5 } });
}

test "a go method the value table names reports without a fix" {
    const source = "package p\n\nimport \"strings\"\n\n" ++
        "func run(builder *strings.Builder, s string) {\n\tbuilder.WriteString(s)\n}\n";

    try expect_count(.go, source, 1);
    try testing.expect_fixed(@This(), .go, &.{ .expected = source, .source = source }, .unsafe);
}

test "a go method call never takes its arity from a same-named function of the file" {
    const source = "package p\n\ntype pair struct{}\n\n" ++
        "func (p pair) String() (string, error) {\n" ++
        "\treturn \"\", nil\n}\n\nfunc run(command *Command) {\n" ++
        "\tcommand.Flags().String(\"name\", \"\", \"usage\")\n}\n";

    try expect_count(.go, source, 1);
    try testing.expect_fixed(@This(), .go, &.{ .expected = source, .source = source }, .unsafe);
}

test "a django command writes through an output wrapper that returns nothing" {
    const command = "from django.core.management.base import BaseCommand\n\n\n" ++
        "class Command(BaseCommand):\n    def handle(self, *args, **options):\n" ++
        "        self.stdout.write(self.style.SUCCESS(\"Closed.\"))\n" ++
        "        self.stderr.write(\"Failed.\")\n";

    const standard = "import sys\n\n\ndef emit():\n    sys.stdout.write(\"x\")\n";

    try testing.expect_quiet(@This(), .python, command);
    try expect_count(.python, standard, 1);
}

test "a value discarded behind await is reported" {
    const python = "async def fetch() -> int:\n    return 1\n\n\n" ++
        "async def done() -> None:\n    return None\n\n\n" ++
        "async def run() -> None:\n    await fetch()\n    await done()\n";

    const javascript = "async function fetchOne() {\n    return 1;\n}\n\n" ++
        "async function run() {\n    await fetchOne();\n}\n";

    const rust = "async fn fetch() -> u32 {\n    1\n}\n\nasync fn run() {\n    fetch().await;\n}\n";

    try expect_count(.python, python, 1);
    try expect_count(.javascript, javascript, 1);
    try expect_count(.rust, rust, 1);
}

test "a zig signature that resolves to void returns nothing" {
    const source = "const Void = void;\n\nfn aliased() Void {}\n\nfn paren() (void) {}\n\n" ++
        "fn typeof_void() @TypeOf({}) {}\n\nfn generic_void(comptime T: type) T {}\n\n" ++
        "pub fn run() void {\n    aliased();\n    paren();\n    typeof_void();\n" ++
        "    generic_void(void);\n}\n";

    const value = "const Count = u32;\n\nfn count() Count {\n    return 1;\n}\n\n" ++
        "pub fn run() void {\n    count();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
    try expect_count(.zig, value, 1);
}

test "a python method reached through self or its class is judged by its signature" {
    const source = "class K:\n    def value(self) -> int:\n        return 1\n\n" ++
        "    def close(self) -> None:\n        return None\n\n" ++
        "    def run(self) -> None:\n        self.value()\n        K.value(self)\n" ++
        "        self.close()\n\n\ndef gives() -> int:\n    return 1\n\n\n" ++
        "def main() -> None:\n    gives()\n";

    try expect_count(.python, source, 3);
}

test "a module call is never judged by a local function of its leaf" {
    const source = "import subprocess\n\n\ndef run():\n    print(1)\n\n\n" ++
        "def main():\n    subprocess.run([\"x\"])\n";

    const method = "import subprocess\n\n\nclass Runner:\n    def run(self):\n" ++
        "        print(1)\n\n\ndef main():\n    subprocess.run([\"x\"])\n";

    try expect_count(.python, source, 1);
    try expect_count(.python, method, 1);
}

test "a self call no method of its own class answers reads a same-named method of the file" {
    const source = "class Base:\n    def write(self, data):\n        print(data)\n\n\n" ++
        "class Child(Base):\n    def run(self):\n        self.write(\"x\")\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a self call never reads a free function of the same name" {
    const source = "import logging\n\n\ndef setLevel(level):\n    return level\n\n\n" ++
        "class Handler(logging.Handler):\n    def quiet(self):\n" ++
        "        self.setLevel(logging.ERROR)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a call through a variable of a foreign type never reads a method of another type" {
    const source = "use std::fs::OpenOptions;\n\npub struct Uring {\n    create: bool,\n}\n\n" ++
        "impl Uring {\n    pub fn create(&mut self, create: bool) -> &mut Self {\n" ++
        "        self.create = create;\n        self\n    }\n}\n\n" ++
        "impl From<Uring> for OpenOptions {\n    fn from(value: Uring) -> Self {\n" ++
        "        let mut options = OpenOptions::new();\n        options.create(value.create);\n" ++
        "        options\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a zig error union reports without a discard fix" {
    const source = "fn read() !u32 {\n    return 1;\n}\n\npub fn run() void {\n    read();\n}\n";

    try expect_count(.zig, source, 1);
    try testing.expect_fixed(@This(), .zig, &.{ .expected = source, .source = source }, .unsafe);
}

test "a go variable declared with the file's own type is judged by that type's method" {
    const source = "package p\n\nimport \"io\"\n\ntype trackingWriter struct {\n" ++
        "\tinner io.Writer\n}\n\nfunc (t *trackingWriter) Flush() {}\n\n" ++
        "func (t *trackingWriter) Written() int {\n\treturn 0\n}\n\nfunc run() {\n" ++
        "\tvar direct trackingWriter\n\tvar pointed *trackingWriter\n\tdirect.Flush()\n" ++
        "\tpointed.Flush()\n\tdirect.Written()\n}\n";

    try testing.expect_anchors(@This(), .go, source, &.{.{ 20, 2 }});
}

test "a call through the file's own interface reads the methods that implement it" {
    const source = "package p\n\ntype encoder interface {\n\tEncode(dst []byte)\n}\n\n" ++
        "type byteEncoder byte\n\nfunc (c byteEncoder) Encode(dst []byte) {\n" ++
        "\tdst[0] = byte(c)\n}\n\nfunc run(e encoder, dst []byte) {\n\te.Encode(dst)\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a condition after an init statement uses its call, and the statements around it discard" {
    const go = "package p\n\nfunc a() int { return 1 }\n\n" ++
        "func b(c int) bool { return c > 0 }\n\n" ++
        "func d() {\n\tif c := a(); b(c) {\n\t}\n\tfor c := 0; b(c); c++ {\n\t}\n" ++
        "\tswitch c := a(); b(c) {\n\t}\n\tif a(); b(1) {\n\t} else if a(); b(2) {\n\t}\n" ++
        "\tfor a(); b(1); a() {\n\t}\n\tfor range a() {\n\t}\n}\n";

    const go_fixed = "package p\n\nfunc a() int { return 1 }\n\n" ++
        "func b(c int) bool { return c > 0 }\n\n" ++
        "func d() {\n\tif c := a(); b(c) {\n\t}\n\tfor c := 0; b(c); c++ {\n\t}\n" ++
        "\tswitch c := a(); b(c) {\n\t}\n\tif _ = a(); b(1) {\n\t} " ++
        "else if _ = a(); b(2) {\n\t}\n\tfor _ = a(); b(1); _ = a() {\n\t}\n" ++
        "\tfor range a() {\n\t}\n}\n";

    const odin = "package p\n\na :: proc() -> int { return 1 }\n\n" ++
        "b :: proc(c: int) -> bool { return c > 0 }\n\nd :: proc() {\n" ++
        "    if c := a(); b(c) {\n    }\n    for c := 0; b(c); c += 1 {\n    }\n" ++
        "    e: if c := a(); b(c) {\n    }\n    f: if a(); b(1) {\n    }\n" ++
        "    for ; b(1); a() {\n    }\n}\n";

    try testing.expect_anchors(@This(), .go, go, &.{
        .{ 14, 5 },
        .{ 15, 12 },
        .{ 17, 6 },
        .{ 17, 17 },
    });

    try testing.expect_fixed(@This(), .go, &.{ .expected = go_fixed, .source = go }, .safe);
    try testing.expect_anchors(@This(), .odin, odin, &.{ .{ 14, 11 }, .{ 16, 17 } });
}

test "a go call is judged by the signature the file's own interface or func field spells" {
    const quiet = "package p\n\ntype flusher interface {\n\tFlush()\n\tClose() error\n}\n\n" ++
        "type hooks struct {\n\tSync func()\n}\n\nfunc run(f flusher, h hooks) {\n" ++
        "\tf.Flush()\n\th.Sync()\n\tvar g flusher\n\tg.Flush()\n}\n";

    const valued = "package p\n\ntype flusher interface {\n\tFlush() int\n\tClose() error\n" ++
        "\tCount() int\n}\n\ntype hooks struct {\n\tSync func() error\n" ++
        "\tNext func() (int, error)\n}\n\nfunc run(f flusher, h hooks) {\n\tf.Flush()\n" ++
        "\tf.Close()\n\tf.Count()\n\th.Sync()\n\th.Next()\n}\n";

    try testing.expect_quiet(@This(), .go, quiet);

    try testing.expect_anchors(@This(), .go, valued, &.{
        .{ 15, 2 },
        .{ 16, 2 },
        .{ 17, 2 },
        .{ 18, 2 },
        .{ 19, 2 },
    });
}

test "a call on another call's value reads its same-named functions by their signatures" {
    const source = "const Queue = struct {\n    fn object(queue: *Queue) *Queue {\n" ++
        "        return queue;\n    }\n\n" ++
        "    fn @\"suspend\"(queue: *Queue) callconv(.c) void {\n        _ = queue;\n    }\n" ++
        "};\n\npub fn run(queue: *Queue) void {\n    queue.object().@\"suspend\"();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a python raises context exempts only its final statement" {
    const quiet = "import pytest\n\n\ndef parse(text: str) -> int:\n    return int(text)\n\n\n" ++
        "def test_bad():\n    with pytest.raises(ValueError):\n        parse(\"x\")\n\n\n" ++
        "class Case:\n    def test_assert(self, items):\n" ++
        "        with self.assertRaises(IndexError):\n            items.pop()\n";

    const earlier = "import pytest\n\n\ndef parse(text: str) -> int:\n    return int(text)\n\n\n" ++
        "def test_bad(items):\n    with pytest.raises(ValueError):\n        sorted(items)\n" ++
        "        parse(\"x\")\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, earlier, 1);
}

test "a python bare call resolves in lexical scope and ignores method tables" {
    const quiet = "def total() -> int:\n    return 1\n\n\ndef main(total):\n    total()\n\n\n" ++
        "class Publisher:\n    def publish(self):\n        return self\n\n" ++
        "    def run(self):\n        publish(self)\n\n\ndef other():\n    read()\n";

    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python niladic value method with arguments and django write are quiet" {
    const quiet = "from django.http import HttpResponse\nfrom django.test.client import " ++
        "FakePayload\n\n\ndef draw(plot, response: HttpResponse, payload: FakePayload):\n" ++
        "    plot.title(\"Orders\")\n    response.write(\"ok\")\n    payload.write(\"body\")\n" ++
        "    created = HttpResponse()\n    created.write(\"more\")\n";

    const valued = "def format_name(name: str):\n    name.title()\n    name.upper()\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, valued, 2);
}

test "a python local function and qualified value name outrank void method names" {
    const reported = "import os\n\n\ndef close() -> int:\n    return 1\n\n\n" ++
        "def run(name: str):\n    close()\n    os.path.join(\"orders\", name)\n";

    const quiet = "def run(thread):\n    thread.join()\n";

    try expect_count(.python, reported, 2);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "an unawaited python coroutine and a generator call are reported" {
    const reported = "async def publish() -> None:\n    pass\n\n\ndef stream():\n" ++
        "    yield 1\n\n\ndef run() -> None:\n    publish()\n    stream()\n";

    const quiet = "async def publish() -> None:\n    pass\n\n\ndef outer() -> None:\n" ++
        "    def inner():\n        yield 1\n\n    return None\n\n\n" ++
        "async def run() -> None:\n    await publish()\n    outer()\n";

    try expect_count(.python, reported, 2);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python call imported directly or through an alias resolves its qualified name" {
    const reported = "import os.path as op\nimport subprocess as sp\n" ++
        "from os import path as p\nfrom subprocess import run as r\n" ++
        "from os.path import join\n\n\ndef work(name: str):\n    sp.run([\"ls\"])\n" ++
        "    r([\"ls\"])\n    op.join(\"orders\", name)\n    p.join(\"orders\", name)\n" ++
        "    join(\"orders\", name)\n";

    const quiet = "from os import remove as rm\n\n\ndef clean():\n    rm(\"tmp\")\n";

    try expect_count(.python, reported, 5);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python test helper in a package with init or conftest is not a fixture" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "tests/pkg");
    try temporary.dir.createDirPath(io, "tests/raw");
    try temporary.dir.writeFile(io, .{ .sub_path = "tests/pkg/__init__.py", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "tests/pkg/factories.py", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "tests/raw/sample.py", .data = "" });

    const gpa = std.testing.allocator;
    const helper_path = try temporary.dir.realPathFileAlloc(io, "tests/pkg/factories.py", gpa);
    defer gpa.free(helper_path);

    const fixture_path = try temporary.dir.realPathFileAlloc(io, "tests/raw/sample.py", gpa);
    defer gpa.free(fixture_path);

    var front_cap = testing.limits.front;
    front_cap.semantic = null;

    var imports: Imports = undefined;

    try imports.init(gpa, io, &.{
        .front = front_cap,
        .path_bytes_max = 1_024,
        .source_bytes_max = 1_024,
    });

    defer imports.deinit(gpa);

    const source = "def make(items):\n    sorted(items)\n";
    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, source);
    defer fixture.deinit();

    var helper_context = fixture.context;
    helper_context.imports = &imports;
    helper_context.path = helper_path;

    try std.testing.expect(!file_is_a_fixture(&helper_context));

    var raw_context = fixture.context;
    raw_context.imports = &imports;
    raw_context.path = fixture_path;

    try std.testing.expect(file_is_a_fixture(&raw_context));

    var settled = testing.settings;
    settled.project_path = "tests/conftest.py";

    var findings = try testing.analyze_settled(@This(), .python, source, &settled);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a zig chained receiver or foreign void alias is quiet" {
    const quiet = "const other = @import(\"other.zig\");\n" ++
        "const Void = other.Void;\n\nfn add() u32 {\n    return 1;\n}\n\n" ++
        "fn foreign_step() other.Void {}\n\nfn aliased_step() Void {}\n\n" ++
        "pub fn run(deps: anytype, step: anytype) void {\n" ++
        "    deps.terminal(.fast).add(step);\n    deps.items[0].add(step);\n" ++
        "    foreign_step();\n    aliased_step();\n}\n";

    const valued = "const Count = u32;\n\nfn add() Count {\n    return 1;\n}\n\n" ++
        "pub fn run() void {\n    add();\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, valued, 1);
}

test "a python chained method call is judged by its outermost method" {
    const quiet = "def work(path, rows, row, name, key, items):\n" ++
        "    open(path).close()\n    list(rows).append(key)\n    next(rows).close()\n" ++
        "    getattr(row, name).remove(key)\n    getattr(row, name).touch()\n" ++
        "    items[0].open()\n";

    const reported = "import os\n\n\ndef work(path, rows, row, name, a, b):\n" ++
        "    os.path.join(a, b)\n    open(path)\n    list(rows)\n    next(rows)\n" ++
        "    getattr(row, name)\n    open(path).read()\n    list(rows).pop()\n" ++
        "    Queue().get()\n";

    const javascript_quiet = "function run(handler, onError, obj, text) {\n" ++
        "    fetch(\"sources.tar\").then(handler, onError);\n" ++
        "    fetch(\"sources.tar\").then(handler).catch(onError);\n" ++
        "    Object.keys(obj).forEach((k) => k);\n" ++
        "    JSON.parse(text).forEach((k) => k);\n" ++
        "    JSON.stringify(obj).to(\"out.json\");\n}\n";

    const javascript_reported = "function run(handler, fn1, fn2, obj) {\n" ++
        "    fetch(\"sources.tar\");\n" ++
        "    fetch(\"sources.tar\").then(handler);\n" ++
        "    fetch(\"sources.tar\").then(fn1).then(fn2);\n" ++
        "    Object.keys(obj).join(\",\");\n}\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 8);
    try testing.expect_quiet(@This(), .javascript, javascript_quiet);
    try expect_count(.javascript, javascript_reported, 4);
}

test "a python quoted None, NoReturn, or Never return type discards no value" {
    const quiet = "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
        "    import typing as t\n    from typing import NoReturn as NR\n\n\n" ++
        "def stop_double() -> \"None\":\n    print(1)\n\n\n" ++
        "def stop_single() -> ' None ':\n    print(1)\n\n\n" ++
        "def abort_noreturn() -> \"NoReturn\":\n    raise SystemExit(1)\n\n\n" ++
        "def abort_never() -> 'Never':\n    raise SystemExit(1)\n\n\n" ++
        "def abort_qualified() -> \"typing.NoReturn\":\n    raise SystemExit(1)\n\n\n" ++
        "def abort_typing_never() -> 'typing.Never':\n    raise SystemExit(1)\n\n\n" ++
        "def abort_ext_noreturn() -> \"typing_extensions.NoReturn\":\n" ++
        "    raise SystemExit(1)\n\n\n" ++
        "def abort_ext_never() -> 'typing_extensions.Never':\n" ++
        "    raise SystemExit(1)\n\n\n" ++
        "def abort_aliased() -> \"NR\":\n    raise SystemExit(1)\n\n\n" ++
        "def abort_mod_aliased() -> \"t.NoReturn\":\n    raise SystemExit(1)\n\n\n" ++
        "async def async_stop() -> \"None\":\n    print(1)\n\n\n" ++
        "class Runner:\n    def finish(self) -> \"None\":\n        print(1)\n\n" ++
        "    def run(self) -> None:\n        self.finish()\n\n\n" ++
        "async def main() -> None:\n    stop_double()\n    stop_single()\n" ++
        "    abort_noreturn()\n    abort_never()\n    abort_qualified()\n" ++
        "    abort_typing_never()\n    abort_ext_noreturn()\n    abort_ext_never()\n" ++
        "    abort_aliased()\n    abort_mod_aliased()\n    await async_stop()\n";

    const valued = "def give() -> \"int\":\n    return 1\n\n\n" ++
        "def maybe() -> \"None | int\":\n    return 1\n\n\n" ++
        "async def async_stop() -> \"None\":\n    print(1)\n\n\n" ++
        "def main() -> None:\n    give()\n    maybe()\n    async_stop()\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, valued, 3);
}

test "a python os, builtin, or renamed stdlib import reports across every import form" {
    const reported = "import builtins as b\nimport os as operating\n" ++
        "from builtins import len as length\nfrom copy import copy as clone\n" ++
        "from os import read\nfrom os import read as os_read\n" ++
        "from os import write as os_write\nfrom os.path import split as split_path\n" ++
        "from subprocess import check_output as co\n\n\n" ++
        "def work(items: list[int], path: str):\n    read(1, 8)\n    os_read(1, 8)\n" ++
        "    operating.read(1, 8)\n    os_write(1, b\"x\")\n    operating.write(1, b\"x\")\n" ++
        "    split_path(path)\n    co([\"ls\"])\n    length(items)\n    b.len(items)\n" ++
        "    clone(items)\n";

    const quiet = "import mymod as subprocess\nimport os as operating\n" ++
        "from builtins import print as emit\nfrom django.http import HttpResponse as HR\n" ++
        "from mymod import read\nfrom mymod import read as custom_read\n\n\n" ++
        "def work(response: HR):\n    read(1, 8)\n    custom_read(1, 8)\n" ++
        "    subprocess.run([\"ls\"])\n    operating.replace(\"a\", \"b\")\n" ++
        "    emit(\"ok\")\n    response.write(\"ok\")\n" ++
        "    created = HR()\n    created.write(\"more\")\n";

    try expect_count(.python, reported, 10);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python fix is withheld when assigning underscore would shadow gettext or a read" {
    const outer_gettext = "from gettext import gettext as _\n\n\n" ++
        "def save(items):\n    sorted(items)\n    return _(\"Saved\")\n";

    const nested_gettext = "from gettext import gettext as _\n\n\n" ++
        "def save(items):\n    sorted(items)\n\n" ++
        "    def label():\n        return _(\"Saved\")\n\n" ++
        "    return label()\n";

    const unresolved_gettext = "def save(items):\n    sorted(items)\n    return _(\"Saved\")\n";
    const module_gettext = "from gettext import gettext as _\n\nsorted([2, 1])\n";
    const module_read = "sorted([2, 1])\n\n\ndef greet():\n    return _(\"Hi\")\n";

    const sibling_ok = "from gettext import gettext as _\n\n\n" ++
        "def clean(items):\n    sorted(items)\n\n\ndef greet():\n    return _(\"Hi\")\n";

    const sibling_expected = "from gettext import gettext as _\n\n\n" ++
        "def clean(items):\n    _ = sorted(items)\n\n\ndef greet():\n    return _(\"Hi\")\n";

    const withheld = [_][]const u8{
        outer_gettext,
        nested_gettext,
        unresolved_gettext,
        module_gettext,
        module_read,
    };

    for (withheld) |source| {
        try expect_count(.python, source, 1);
        try testing.expect_fixed(
            @This(),
            .python,
            &.{ .expected = source, .source = source },
            .safe,
        );
    }

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = sibling_expected, .source = sibling_ok },
        .safe,
    );
}

test "TIGER-1707 super write in an HttpResponse subclass discards nothing" {
    const quiet =
        \\from django.http import HttpResponse as Response
        \\
        \\
        \\class Streamed(Response):
        \\    def write(self, content):
        \\        super().write(content)
        \\
        \\    def flush_all(self, content):
        \\        def inner():
        \\            super(Streamed, self).write(content)
        \\
        \\        parent = super()
        \\        parent.write(content)
        \\        inner()
        \\
        \\
        \\class Deep(Streamed):
        \\    def write(self, content):
        \\        super().write(content)
        \\
    ;

    const loud =
        \\from django.http import HttpResponse
        \\
        \\
        \\class Writer:
        \\    def write(self, content):
        \\        return len(content)
        \\
        \\
        \\class Logged(Writer):
        \\    def write(self, content):
        \\        super().write(content)
        \\
        \\
        \\class Counting(HttpResponse):
        \\    def write(self, content):
        \\        super().write(content)
        \\        return len(content)
        \\
        \\
        \\class Deep(Counting):
        \\    def write(self, content):
        \\        super(Deep, self).write(content)
        \\
    ;

    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, loud, &.{ .{ 11, 9 }, .{ 22, 9 } });
}

test "django HttpResponse siblings and same-file subclasses have void write" {
    const quiet = "from django.http import (\n" ++
        "    HttpResponse as HR,\n" ++
        "    HttpResponseBadRequest,\n" ++
        "    HttpResponseForbidden,\n" ++
        "    HttpResponseGone,\n" ++
        "    HttpResponseNotAllowed,\n" ++
        "    HttpResponseNotFound,\n" ++
        "    HttpResponseNotModified,\n" ++
        "    HttpResponsePermanentRedirect,\n" ++
        "    HttpResponseRedirect,\n" ++
        "    HttpResponseServerError,\n" ++
        ")\n\n\n" ++
        "class OtherWriter:\n" ++
        "    def write(self, data: str) -> int:\n" ++
        "        return len(data)\n\n\n" ++
        "class CsvResponse(HR):\n" ++
        "    def add_row(self, row: str) -> None:\n" ++
        "        self.write(row)\n\n\n" ++
        "class ExportResponse(CsvResponse):\n" ++
        "    pass\n\n\n" ++
        "def respond(\n" ++
        "    missing: HttpResponseNotFound,\n" ++
        "    csv_out: CsvResponse,\n" ++
        "    export: ExportResponse,\n" ++
        "):\n" ++
        "    missing.write(\"missing\")\n" ++
        "    csv_out.write(\"a,b\")\n" ++
        "    export.write(\"c,d\")\n" ++
        "    a = HttpResponseNotFound()\n" ++
        "    a.write(\"missing\")\n" ++
        "    b = HttpResponseBadRequest()\n" ++
        "    b.write(\"bad\")\n" ++
        "    c = HttpResponseRedirect(\"/\")\n" ++
        "    c.write(\"go\")\n" ++
        "    d = HttpResponsePermanentRedirect(\"/\")\n" ++
        "    d.write(\"go\")\n" ++
        "    e = HttpResponseNotModified()\n" ++
        "    e.write(\"same\")\n" ++
        "    f = HttpResponseForbidden()\n" ++
        "    f.write(\"no\")\n" ++
        "    g = HttpResponseNotAllowed([\"GET\"])\n" ++
        "    g.write(\"no\")\n" ++
        "    h = HttpResponseGone()\n" ++
        "    h.write(\"gone\")\n" ++
        "    i = HttpResponseServerError()\n" ++
        "    i.write(\"err\")\n" ++
        "    j = CsvResponse(content_type=\"text/csv\")\n" ++
        "    j.write(\"a,b\")\n" ++
        "    k = ExportResponse()\n" ++
        "    k.write(\"x,y\")\n" ++
        "    HttpResponseNotFound().write(\"inline\")\n";

    const loud = "from django.http import HttpResponse\n\n\n" ++
        "class Plain:\n" ++
        "    pass\n\n\n" ++
        "class CountingResponse(HttpResponse):\n" ++
        "    def write(self, data: str) -> int:\n" ++
        "        return len(data)\n\n\n" ++
        "class SubCounting(CountingResponse):\n" ++
        "    pass\n\n\n" ++
        "def work():\n" ++
        "    p = Plain()\n" ++
        "    p.write(\"x\")\n" ++
        "    r = CountingResponse()\n" ++
        "    r.write(\"x\")\n" ++
        "    s = SubCounting()\n" ++
        "    s.write(\"x\")\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 3);
}

test "awaiting a typescript Promise of void, undefined, or never discards nothing" {
    const quiet = "async function work(): Promise<void> {\n    await null;\n}\n" ++
        "async function none(): Promise<undefined> {\n    await null;\n}\n" ++
        "async function abort(): Promise<never> {\n    throw new Error(\"x\");\n}\n" ++
        "function like(): PromiseLike<void | undefined> {\n    return Promise.resolve();\n}\n" ++
        "class Viewer {\n    async render(): Promise<void> {\n        await null;\n    }\n" ++
        "    async run() {\n        await this.render();\n    }\n}\n" ++
        "async function main() {\n    await work();\n    await none();\n" ++
        "    await abort();\n    await like();\n}\n";

    const reported = "async function work(): Promise<void> {\n    await null;\n}\n" ++
        "async function value(): Promise<number> {\n    return 1;\n}\n" ++
        "async function main() {\n    work();\n    await value();\n}\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
    try expect_count(.typescript, reported, 2);
}

test "typescript never, asserts, undefined, parenthesised, and commented void return nothing" {
    const quiet = "function fail(): never {\n    throw new Error(\"x\");\n}\n" ++
        "function checkType(v: unknown): asserts v is string {\n" ++
        "    if (!v) throw new Error();\n}\n" ++
        "function checkFlag(c: unknown): asserts c {\n    if (!c) throw new Error();\n}\n" ++
        "function undef(): undefined {\n    return undefined;\n}\n" ++
        "function unionVoid(): void | undefined {\n    return undefined;\n}\n" ++
        "function parenVoid(): (void) {}\n" ++
        "function commentVoid(): /* note */ void {}\n" ++
        "function run(x: unknown) {\n    fail();\n    checkType(x);\n    checkFlag(x);\n" ++
        "    undef();\n    unionVoid();\n    parenVoid();\n    commentVoid();\n}\n";

    const reported = "function isStr(v: unknown): v is string {\n" ++
        "    return typeof v === \"string\";\n}\n" ++
        "function maybe(): void | number {\n    return 1;\n}\n" ++
        "function run(x: unknown) {\n    isStr(x);\n    maybe();\n}\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
    try expect_count(.typescript, reported, 2);
}

test "a javascript bare call resolves in lexical scope and ignores class methods" {
    const quiet = "import { render } from \"preact\";\n" ++
        "class Widget {\n    render() {\n        return 1;\n    }\n}\n" ++
        "function join() {\n    return 1;\n}\n" ++
        "function run(join) {\n    render();\n    join();\n}\n";

    const reported = "class Registry {\n    registerTokenType(): void {}\n" ++
        "    visitAll(): void {}\n}\n" ++
        "function visitAll(): number {\n    return 1;\n}\n" ++
        "function outer() {\n" ++
        "    function registerTokenType(): string {\n        return \"a\";\n    }\n" ++
        "    registerTokenType();\n    visitAll();\n}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try expect_count(.typescript, reported, 2);
}

test "a javascript expression-bodied arrow reports values and spares known void calls" {
    const reported = "const compute = () => 42;\n" ++
        "function run() {\n    compute();\n}\n";

    const quiet = "const log = (x) => console.log(x);\n" ++
        "function stop(): void {}\n" ++
        "const wrap = () => stop();\n" ++
        "const iter = (xs: number[]) => xs.forEach((n) => console.log(n));\n" ++
        "function run(xs: number[]) {\n    log(\"a\");\n    wrap();\n    iter(xs);\n}\n";

    try expect_count(.javascript, reported, 1);
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "javascript braceless bodies, case clauses, labels, ASI, and assert helpers report" {
    const control_flow = "function run(c, values) {\n" ++
        "    if (c) values.join(\",\");\n" ++
        "    else values.join(\",\");\n" ++
        "    for (const v of values) v.join(\",\");\n" ++
        "    while (values.length) values.pop();\n" ++
        "    switch (c) {\n        case 1: values.join(\",\"); break;\n" ++
        "        default: values.join(\",\");\n    }\n" ++
        "    outer: values.join(\",\");\n}\n";

    const asi = "function f() {\n    return 1;\n}\n" ++
        "function run(values) {\n    f()\n    f()\n" ++
        "    const a = \"x\"\n    values.join(\",\")\n}\n";

    const helpers = "function assertChunk(text: string, offset: number) {\n" ++
        "    return { chunk: text, offset };\n}\n" ++
        "function expectQuickInfo(v: string) {\n    return v;\n}\n" ++
        "function assertIsArray<T>(x: T) {\n    return x;\n}\n" ++
        "function assert(x: number) {\n    return x;\n}\n" ++
        "function run() {\n    assertChunk(\"a\", 0);\n    expectQuickInfo(\"b\");\n" ++
        "    assertIsArray<number>(1);\n    assert(1);\n}\n";

    try expect_count(.javascript, control_flow, 7);
    try expect_count(.javascript, asi, 3);
    try expect_count(.typescript, helpers, 4);
}

test "javascript files under fixture or fixtures directories are exempt" {
    const source = "test(\"sample\", () => {\n    [1, 2].join(\",\");\n});\n";

    const paths = [_][]const u8{
        "proj/fixtures/a.js",
        "proj/fixture/a.ts",
        "tests/fixtures/indent.js",
    };

    for (paths) |path| {
        var settled = testing.settings;
        settled.project_path = path;

        var findings = try testing.analyze_settled(@This(), .javascript, source, &settled);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 0), findings.count());
    }
}

test "javascript unawaited async, generator, module-level, static block, and new calls report" {
    const reported = "async function work() {\n    await null;\n}\n" ++
        "function* gen() {}\n" ++
        "class Box {\n    static {\n        [1, 2].join(\",\");\n    }\n}\n" ++
        "work();\n" ++
        "gen();\n" ++
        "[1, 2].join(\",\");\n" ++
        "new Date();\n";

    const quiet = "async function work() {\n    await null;\n}\n" ++
        "async function run() {\n    await work();\n" ++
        "    await new Promise((r) => setTimeout(r, 0));\n}\n";

    try expect_count(.javascript, reported, 5);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript unawaited async IIFEs report while awaited and void ones stay quiet" {
    const reported =
        \\(async () => {
        \\    await null;
        \\})();
        \\(async function () {
        \\    await null;
        \\})();
        \\(async function main() {
        \\    await null;
        \\})();
        \\(function* () {
        \\    yield 1;
        \\})();
        \\
    ;

    const quiet =
        \\async function run() {
        \\    await (async () => {
        \\        await null;
        \\    })();
        \\    void (async () => {
        \\        await null;
        \\    })();
        \\    (async () => {
        \\        await null;
        \\    })().catch((e) => console.error(e));
        \\    (() => {
        \\        console.log(1);
        \\    })();
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 1, 1 },
        .{ 4, 1 },
        .{ 7, 1 },
        .{ 10, 1 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript call-result last-name lookup and single-argument then reporting" {
    const lastname_reported =
        \\function String(name) { return 1; }
        \\export function run(command) {
        \\    command.Flags().String("x");
        \\}
        \\
    ;

    const lastname_quiet =
        \\class Matcher {
        \\    toParse() { return 1; }
        \\}
        \\function String(name) { return 1; }
        \\export function run(expect, foo, o) {
        \\    expect.soft(o).toParse();
        \\    foo.String("x");
        \\    Object.keys(o).forEach((k) => k);
        \\    JSON.stringify(o).to("out.json");
        \\}
        \\
    ;

    const then_reported =
        \\function run(handler, fn1, fn2) {
        \\    fetch("sources.tar").then(handler);
        \\    fetch("sources.tar").then(fn1).then(fn2);
        \\}
        \\
    ;

    const then_quiet =
        \\async function run(handler, onError) {
        \\    fetch("sources.tar").then(handler, onError);
        \\    fetch("sources.tar").then(handler).catch(onError);
        \\    await fetch("sources.tar").then(handler);
        \\    void fetch("sources.tar").then(handler);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, lastname_reported, &.{.{ 3, 5 }});
    try testing.expect_quiet(@This(), .javascript, lastname_quiet);
    try testing.expect_anchors(@This(), .javascript, then_reported, &.{
        .{ 2, 5 },
        .{ 3, 5 },
    });
    try testing.expect_quiet(@This(), .javascript, then_quiet);
}

test "typescript void-typed function fields stay quiet despite arrow assignments" {
    const quiet =
        \\type Cleanup = () => void;
        \\interface Connection {
        \\    onclose?: () => void;
        \\}
        \\export class A {
        \\    private f?: () => void;
        \\    private g: VoidFunction;
        \\    private h: (() => void) | undefined;
        \\    private k: (() => void) | null = null;
        \\    private m?: Cleanup;
        \\    private conn: Connection;
        \\    constructor(private ctorFn?: () => void) {}
        \\    run() {
        \\        this.f?.();
        \\        this.g();
        \\        this.h?.();
        \\        this.k?.();
        \\        this.m?.();
        \\        this.conn.onclose?.();
        \\        this.ctorFn?.();
        \\    }
        \\    set() {
        \\        this.f = () => clearTimeout(1);
        \\        this.g = () => clearTimeout(2);
        \\        this.h = () => clearTimeout(3);
        \\        this.k = () => clearTimeout(4);
        \\        this.m = () => clearTimeout(5);
        \\        this.conn.onclose = () => clearTimeout(6);
        \\        this.ctorFn = () => clearTimeout(7);
        \\    }
        \\}
        \\function localTest() {
        \\    let cleanup: (() => void) | undefined;
        \\    cleanup = () => clearTimeout(1);
        \\    cleanup?.();
        \\}
        \\
    ;

    const reported =
        \\export class B {
        \\    private val?: () => number;
        \\    private asyncFn?: () => Promise<void>;
        \\    async run() {
        \\        this.val?.();
        \\        this.asyncFn?.();
        \\        await this.asyncFn?.();
        \\    }
        \\    set() {
        \\        this.val = () => 42;
        \\        this.asyncFn = async () => { await null; };
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 5, 9 },
        .{ 6, 9 },
    });
}

test "typescript overloaded functions and methods are judged by overload signatures" {
    const free_fn =
        \\function exec(command: string): void;
        \\function exec(command: string, capture: true): string;
        \\function exec(command: string, capture?: true): string | void {
        \\    return capture ? "x" : undefined;
        \\}
        \\function both(a: string): number;
        \\function both(a: number): string;
        \\function both(a: string | number): number | string {
        \\    return a;
        \\}
        \\function append(parent: object, ...children: object[]): void;
        \\function append(parent: object, child: object): object;
        \\function append(parent: object, ...children: object[]): object | void {
        \\    return children[0];
        \\}
        \\export function run(parent: object, children: object[]) {
        \\    exec("ls");
        \\    exec("ls", true);
        \\    both("1");
        \\    append(parent, ...children);
        \\}
        \\
    ;

    const methods =
        \\class Compiler {
        \\    analyze(sf: string, asyncMode: false): void;
        \\    analyze(sf: string, asyncMode: true): Promise<void>;
        \\    analyze(sf: string, asyncMode: boolean): void | Promise<void> {
        \\        return asyncMode ? Promise.resolve() : undefined;
        \\    }
        \\    send(part: string): void;
        \\    send(part: string, id: number): Promise<void>;
        \\    send(part: string, id?: number): void | Promise<void> {
        \\        return id ? Promise.resolve() : undefined;
        \\    }
        \\    async run() {
        \\        this.analyze("a", false);
        \\        this.send("a");
        \\        this.send("a", 1);
        \\        await this.send("a", 1);
        \\    }
        \\}
        \\interface Store {
        \\    put(key: string): void;
        \\    put(key: string, value: number): string;
        \\}
        \\function useStore(store: Store) {
        \\    store.put("k");
        \\    store.put("k", 1);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, free_fn, &.{
        .{ 18, 5 },
        .{ 19, 5 },
    });
    try testing.expect_anchors(@This(), .typescript, methods, &.{
        .{ 15, 9 },
        .{ 25, 5 },
    });
}

test "go testify instance and suite assertions are not discarded values" {
    const source =
        \\package demo
        \\
        \\import (
        \\    "bytes"
        \\    "testing"
        \\    "github.com/stretchr/testify/assert"
        \\    "github.com/stretchr/testify/require"
        \\    "github.com/stretchr/testify/suite"
        \\)
        \\
        \\type DemoSuite struct {
        \\    suite.Suite
        \\}
        \\
        \\func TestInstances(t *testing.T, left []byte, right []byte) {
        \\    a := assert.New(t)
        \\    r := require.New(t)
        \\    a.Equal(1, 2)
        \\    r.Equal(1, 2)
        \\    bytes.Equal(left, right)
        \\}
        \\
        \\func (s *DemoSuite) TestSuite(left []byte, right []byte) {
        \\    s.Equal(1, 2)
        \\    s.Require().Equal(1, 2)
        \\    s.Assert().Equal(1, 2)
        \\    bytes.Equal(left, right)
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 20, 5 },
        .{ 27, 5 },
    });
}

test "python value builtins report directly and through builtins aliases" {
    const direct =
        \\def run(items, name, k, a, b):
        \\    map(str, items)
        \\    filter(None, items)
        \\    set(items)
        \\    frozenset(items)
        \\    dict(a=1)
        \\    bytes(1)
        \\    any(items)
        \\    all(items)
        \\    divmod(1, 2)
        \\    hash(name)
        \\    callable(k)
        \\    id(k)
        \\    type(k)
        \\    vars(k)
        \\    dir(k)
        \\    format(1, "x")
        \\    chr(1)
        \\    ord("a")
        \\    bool(k)
        \\    complex(1)
        \\    bin(1)
        \\    hex(1)
        \\    oct(1)
        \\    pow(2, 3)
        \\    ascii(k)
        \\    slice(1)
        \\    issubclass(a, b)
        \\    bytearray(1)
        \\    memoryview(b)
        \\    globals()
        \\    locals()
        \\    aiter(items)
        \\
    ;

    const aliased =
        \\import builtins
        \\import builtins as b
        \\from builtins import map as m, ord as o
        \\
        \\
        \\def run(items):
        \\    builtins.any(items)
        \\    b.filter(None, items)
        \\    m(str, items)
        \\    o("a")
        \\
    ;

    const quiet =
        \\def run(items, map, set):
        \\    map(str, items)
        \\    set(items)
        \\    result = ord("a")
        \\    assert result > 0
        \\    dict(a=1).clear()
        \\
    ;

    try expect_count(.python, direct, 32);
    try expect_count(.python, aliased, 4);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "rust unawaited async functions, methods, and closures report" {
    const reported =
        \\struct S;
        \\impl S {
        \\    async fn work(&self) {}
        \\    async fn make() {}
        \\    fn run(&self) {
        \\        self.work();
        \\        Self::make();
        \\    }
        \\}
        \\mod inner {
        \\    pub async fn step() {}
        \\}
        \\async fn done() {}
        \\async fn fetch() -> u32 { 1 }
        \\fn run(s: S) {
        \\    done();
        \\    fetch();
        \\    s.work();
        \\    S::make();
        \\    inner::step();
        \\    let f = async || {};
        \\    f();
        \\    let g = || async {};
        \\    g();
        \\    (async || {})();
        \\}
        \\
    ;

    const quiet =
        \\struct S;
        \\impl S {
        \\    async fn work(&self) {}
        \\    async fn make() {}
        \\}
        \\mod inner {
        \\    pub async fn step() {}
        \\}
        \\async fn done() {}
        \\async fn run(s: S) {
        \\    done().await;
        \\    s.work().await;
        \\    S::make().await;
        \\    inner::step().await;
        \\    let f = async || {};
        \\    f().await;
        \\    let g = || async {};
        \\    g().await;
        \\    (async || {})().await;
        \\}
        \\
    ;

    try expect_count(.rust, reported, 10);
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "discard fix is withheld for unawaited futures, coroutines, generators, and lazy adapters" {
    const py_lazy =
        \\import builtins
        \\
        \\
        \\async def a():
        \\    return 1
        \\
        \\
        \\def g():
        \\    yield 1
        \\
        \\
        \\def run(items):
        \\    a()
        \\    g()
        \\    map(print, items)
        \\    filter(None, items)
        \\    zip(items, items)
        \\    reversed(items)
        \\    builtins.map(print, items)
        \\
    ;

    const py_eager =
        \\async def a():
        \\    return 1
        \\
        \\
        \\async def run(items):
        \\    await a()
        \\    sorted(items)
        \\
    ;

    const py_eager_fixed =
        \\async def a():
        \\    return 1
        \\
        \\
        \\async def run(items):
        \\    _ = await a()
        \\    _ = sorted(items)
        \\
    ;

    const rs_lazy =
        \\async fn fetch() -> u32 { 1 }
        \\async fn done() {}
        \\fn run(v: &[u32]) {
        \\    fetch();
        \\    done();
        \\    v.iter().map(|x| x + 1);
        \\    v.iter().filter(|x| **x > 1);
        \\    v.iter().take(2);
        \\    v.iter();
        \\}
        \\
    ;

    const rs_eager =
        \\async fn fetch() -> u32 { 1 }
        \\async fn run(n: u32, opt: &mut Option<u32>) {
        \\    fetch().await;
        \\    n.wrapping_add(1);
        \\    opt.take();
        \\}
        \\
    ;

    const rs_eager_fixed =
        \\async fn fetch() -> u32 { 1 }
        \\async fn run(n: u32, opt: &mut Option<u32>) {
        \\    let _ = fetch().await;
        \\    let _ = n.wrapping_add(1);
        \\    let _ = opt.take();
        \\}
        \\
    ;

    try expect_count(.python, py_lazy, 7);
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = py_lazy, .source = py_lazy },
        .unsafe,
    );
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = py_eager_fixed, .source = py_eager },
        .safe,
    );

    try expect_count(.rust, rs_lazy, 6);
    try testing.expect_fixed(@This(), .rust, &.{ .expected = rs_lazy, .source = rs_lazy }, .unsafe);
    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = rs_eager_fixed, .source = rs_eager },
        .safe,
    );
}

test "odin qualified package calls keep their package in message and fix" {
    const source =
        \\package p
        \\
        \\import "core:strings"
        \\import "core:strconv"
        \\import s "core:strings"
        \\
        \\run :: proc() {
        \\    strings.trim_space(" x ")
        \\    strconv.parse_int("1")
        \\    s.trim_space(" y ")
        \\}
        \\
    ;

    const expected =
        \\package p
        \\
        \\import "core:strings"
        \\import "core:strconv"
        \\import s "core:strings"
        \\
        \\run :: proc() {
        \\    _ = strings.trim_space(" x ")
        \\    _, _ = strconv.parse_int("1")
        \\    _ = s.trim_space(" y ")
        \\}
        \\
    ;

    try testing.expect_findings(@This(), .odin, source, &.{
        "the value strings.trim_space returns is discarded",
        "the value strconv.parse_int returns is discarded",
        "the value s.trim_space returns is discarded",
    });
    try testing.expect_fixed(@This(), .odin, &.{ .expected = expected, .source = source }, .safe);
}

test "rust path calls resolve file-local types, Self, and inline modules" {
    const reported =
        \\struct S;
        \\impl S {
        \\    fn make(n: u32) -> u32 { n }
        \\    fn get(&self) -> u32 { 1 }
        \\    fn reset() {}
        \\    fn run(&self) {
        \\        Self::make(1);
        \\        Self::reset();
        \\    }
        \\}
        \\mod inner {
        \\    pub fn value() -> u32 { 1 }
        \\    pub fn quiet() {}
        \\}
        \\fn run(s: S) {
        \\    S::make(1);
        \\    S::get(&s);
        \\    S::reset();
        \\    inner::value();
        \\    self::inner::value();
        \\    crate::inner::value();
        \\    inner::quiet();
        \\}
        \\
    ;

    const quiet =
        \\fn value() -> u32 { 1 }
        \\fn new() -> u32 { 1 }
        \\fn run() {
        \\    Reader::new();
        \\    super::value();
        \\    other::value();
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, reported, &.{
        .{ 7, 9 },
        .{ 16, 5 },
        .{ 17, 5 },
        .{ 19, 5 },
        .{ 20, 5 },
        .{ 21, 5 },
    });
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "rust std must_use methods report while slice rotations stay quiet" {
    const reported =
        \\fn run(n: u32, s: &str, v: &[u32], o: Option<u32>, r: Result<u32, u32>) {
        \\    n.wrapping_add(1);
        \\    n.saturating_sub(1);
        \\    n.overflowing_mul(2);
        \\    n.pow(2);
        \\    n.abs_diff(1);
        \\    n.rotate_left(1);
        \\    n.rotate_right(1);
        \\    s.trim();
        \\    s.to_uppercase();
        \\    s.to_owned();
        \\    s.to_string();
        \\    v.contains(&1);
        \\    v.iter().filter(|x| **x > 1);
        \\    o.is_some();
        \\    o.is_none();
        \\    r.is_ok();
        \\    r.is_err();
        \\    v.clone();
        \\    v.first();
        \\    v.last();
        \\    v.get(0);
        \\    v.iter().collect::<Vec<_>>();
        \\}
        \\
    ;

    const quiet =
        \\fn run(buf: &mut [u32]) {
        \\    let mut items: Vec<u32> = Vec::new();
        \\    items.rotate_left(1);
        \\    items.rotate_right(1);
        \\    buf.rotate_left(1);
        \\    items.push(1);
        \\    items.clear();
        \\}
        \\
    ;

    try expect_count(.rust, reported, 22);
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "javascript and typescript copying array, string, and math stdlib calls report" {
    const reported =
        \\function run(arr, s, pairs, f, x) {
        \\    arr.toSorted();
        \\    arr.toReversed();
        \\    arr.toSpliced(0, 1);
        \\    arr.with(0, 1);
        \\    arr.reduce((a, b) => a + b, 0);
        \\    arr.reduceRight((a, b) => a + b, 0);
        \\    arr.findIndex(f);
        \\    arr.findLast(f);
        \\    arr.lastIndexOf(1);
        \\    arr.flatMap(f);
        \\    s.substring(0, 1);
        \\    s.trimStart();
        \\    s.trimEnd();
        \\    s.replaceAll("a", "b");
        \\    s.normalize();
        \\    s.charCodeAt(0);
        \\    s.match(/a/);
        \\    s.search(/a/);
        \\    Math.max(1, 2);
        \\    Math.min(1, 2);
        \\    Array.from(arr);
        \\    Array.of(1);
        \\    Array.isArray(arr);
        \\    Object.fromEntries(pairs);
        \\    isNaN(x);
        \\    Date.now();
        \\}
        \\
    ;

    const quiet =
        \\function run(arr) {
        \\    arr.sort();
        \\    arr.reverse();
        \\    arr.splice(0, 1);
        \\    const sorted = arr.toSorted();
        \\    return Math.max(sorted.length, 1);
        \\}
        \\
    ;

    try expect_count(.javascript, reported, 26);
    try expect_count(.typescript, reported, 26);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "zig else-if and comptime if arms in expression position stay quiet" {
    const quiet =
        \\fn merge(a: u32) u32 {
        \\    return a + 1;
        \\}
        \\fn name(n: u32) []const u8 {
        \\    _ = n;
        \\    return "y";
        \\}
        \\pub fn run(x: bool, y: bool, a: u32, k: u32) u32 {
        \\    const t = if (x) 1 else if (y) 2 else merge(a);
        \\    const c = comptime if (true) "x" else name(1);
        \\    const s = switch (k) {
        \\        0 => if (x) 1 else merge(a),
        \\        else => 0,
        \\    };
        \\    _ = c;
        \\    return if (x) t else if (y) s else merge(a);
        \\}
        \\
    ;

    const reported =
        \\fn merge(a: u32) u32 {
        \\    return a + 1;
        \\}
        \\pub fn run(x: bool, a: u32) u32 {
        \\    if (x) merge(a);
        \\    comptime if (true) merge(a);
        \\    const t = if (x) blk: {
        \\        merge(a);
        \\        break :blk 1;
        \\    } else 2;
        \\    return t;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 3);
}

test "the else arm of a zig loop in expression position stays quiet" {
    const quiet =
        \\fn find(at: u32) u32 {
        \\    return at + 1;
        \\}
        \\const Pair = struct { first: u32, second: u32 };
        \\pub fn run(items: []const u32, at: u32, maybe: ?u32) u32 {
        \\    const first = for (items) |item| {
        \\        if (item == at) break item;
        \\    } else find(at);
        \\    var index: u32 = 0;
        \\    const second = while (index < at) : (index += 1) {
        \\        if (index == 3) break index;
        \\    } else find(at);
        \\    const third = for (items) |item| {
        \\        if (item == at) break item;
        \\    } else if (at > 1) find(at) else for (items) |item| {
        \\        if (item == 2) break item;
        \\    } else (find(at));
        \\    const fourth = if (at > 2) for (items) |item| {
        \\        if (item == at) break item;
        \\    } else find(at) else 4;
        \\    const fifth = outer: for (items) |item| {
        \\        for (items) |other| if (other == item) break :outer other;
        \\    } else find(at);
        \\    const sixth = comptime inline for (.{ 1, 2 }) |item| {
        \\        if (item == 3) break item;
        \\    } else find(1);
        \\    const pair: Pair = .{
        \\        .first = for (items) |item| {
        \\            if (item == at) break item;
        \\        } else find(at),
        \\        .second = maybe orelse for (items) |item| {
        \\            if (item == at) break item;
        \\        } else find(at),
        \\    };
        \\    index = first + second + third + fourth + fifth + sixth + pair.first + pair.second;
        \\    return for (items) |item| {
        \\        if (item == at) break item;
        \\    } else find(index);
        \\}
        \\
    ;

    const reported =
        \\fn find(at: u32) u32 {
        \\    return at + 1;
        \\}
        \\pub fn run(items: []const u32, at: u32) u32 {
        \\    for (items) |item| {
        \\        if (item == at) break;
        \\    } else find(at);
        \\    var index: u32 = 0;
        \\    while (index < at) : (index += 1) {
        \\        if (index == 3) break;
        \\    } else find(at);
        \\    if (at > 2) for (items) |item| {
        \\        if (item == at) break;
        \\    } else find(at);
        \\    return index;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 3);
}

test "compound conditional, match, block, logical, and comma expression statements report" {
    const rs_reported =
        \\fn value() -> u32 { 1 }
        \\fn flag() -> bool { true }
        \\fn run(x: bool) {
        \\    if x { value() } else { 0 };
        \\    match x { true => value(), false => 0 };
        \\    { value() };
        \\    x && flag();
        \\    x || flag();
        \\}
        \\
    ;

    const rs_quiet =
        \\fn value() -> u32 { 1 }
        \\fn flag() -> bool { true }
        \\fn side() {}
        \\fn ret_if(x: bool) -> u32 {
        \\    if x { value() } else { 0 }
        \\}
        \\fn ret_match(x: bool) -> u32 {
        \\    match x { true => value(), false => 0 }
        \\}
        \\fn ret_block() -> u32 {
        \\    { value() }
        \\}
        \\fn run(x: bool) {
        \\    let y = if x { value() } else { 0 };
        \\    if flag() { side(); } else { side(); }
        \\    match value() { 1 => side(), _ => side() }
        \\    match x { true if flag() => side(), false => side() }
        \\    flag() && { side(); true };
        \\    assert!(y > 0);
        \\}
        \\
    ;

    const js_reported =
        \\function value() { return 1; }
        \\function run(x) {
        \\    x ? value() : 0;
        \\    x ? 0 : value();
        \\    x && value();
        \\    x || value();
        \\    x ?? value();
        \\    (value(), 0);
        \\}
        \\
    ;

    const js_quiet =
        \\function value() { return 1; }
        \\function side() {}
        \\function run(x) {
        \\    value() ? side() : side();
        \\    value() && side();
        \\    value() || side();
        \\    value() ?? side();
        \\    const y = x ? value() : 0;
        \\    void (x && value());
        \\    return y;
        \\}
        \\
    ;

    const py_reported =
        \\def value() -> int:
        \\    return 1
        \\
        \\
        \\def run(x: bool) -> None:
        \\    x and value()
        \\    x or value()
        \\    value() if x else 0
        \\    0 if x else value()
        \\
    ;

    const py_quiet =
        \\def value() -> int:
        \\    return 1
        \\
        \\
        \\def side() -> None:
        \\    return None
        \\
        \\
        \\def run(x: bool) -> int:
        \\    value() and side()
        \\    value() or side()
        \\    1 if value() else 0
        \\    y = x and value()
        \\    z = value() if x else 0
        \\    return y + z
        \\
    ;

    try expect_count(.rust, rs_reported, 5);
    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = rs_reported, .source = rs_reported },
        .unsafe,
    );
    try testing.expect_quiet(@This(), .rust, rs_quiet);

    try expect_count(.javascript, js_reported, 6);
    try expect_count(.typescript, js_reported, 6);
    try testing.expect_quiet(@This(), .javascript, js_quiet);

    try expect_count(.python, py_reported, 4);
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = py_reported, .source = py_reported },
        .unsafe,
    );
    try testing.expect_quiet(@This(), .python, py_quiet);
}

test "TIGER-434 only a block that expects a failure exempts its last statement" {
    const parse = "\n\ndef parse(text):\n    return int(text)\n\n\n";

    const quiet = [_][]const u8{
        "import pytest as pt" ++ parse ++
            "def check():\n    with pt.raises(ValueError):\n        parse(\"a\")\n",
        "from pytest import raises as fails" ++ parse ++
            "def check():\n    with fails(ValueError):\n        parse(\"a\")\n",
        "from numpy.testing import assert_raises, assert_raises_regex" ++ parse ++
            "def check():\n    with assert_raises(ValueError):\n        parse(\"a\")\n" ++
            "    with assert_raises_regex(ValueError, \"a\"):\n        parse(\"b\")\n",
        "import numpy as np" ++ parse ++
            "def check():\n    with np.testing.assert_raises(ValueError):\n" ++
            "        parse(\"a\")\n",
    };

    const reported = [_][]const u8{
        "from mylib import raises" ++ parse ++
            "def check():\n    with raises(ValueError):\n        parse(\"a\")\n",
        "import os" ++ parse ++
            "def check(helper):\n    with helper.raises(ValueError):\n        parse(\"a\")\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
    for (reported) |source| try expect_count(.python, source, 1);
}

test "TIGER-440 a python helper that a neighbouring module imports is no fixture" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "tests/raw");
    try temporary.dir.writeFile(io, .{ .sub_path = "tests/factories.py", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "tests/raw/sample.py", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "tests/driver.py", .data = "" });

    try temporary.dir.writeFile(io, .{
        .sub_path = "tests/test_orders.py",
        .data = "from factories import make_order\n",
    });

    try temporary.dir.writeFile(io, .{ .sub_path = "run.py", .data = "import tests.driver\n" });

    var front_cap = testing.limits.front;
    front_cap.semantic = null;

    var imports: Imports = undefined;
    const gpa = std.testing.allocator;

    try imports.init(gpa, io, &.{
        .front = front_cap,
        .path_bytes_max = 1_024,
        .source_bytes_max = 1_024,
    });

    defer imports.deinit(gpa);

    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, "def make(items):\n    sorted(items)\n");
    defer fixture.deinit();

    for ([_]struct { []const u8, bool }{
        .{ "tests/driver.py", false },
        .{ "tests/factories.py", false },
        .{ "tests/raw/sample.py", true },
    }) |row| {
        const path = try temporary.dir.realPathFileAlloc(io, row[0], gpa);
        defer gpa.free(path);

        var context = fixture.context;
        context.imports = &imports;
        context.path = path;

        try std.testing.expectEqual(row[1], file_is_a_fixture(&context));
    }
}

test "TIGER-1389 a python builtin that only makes an object reports" {
    try expect_count(
        .python,
        "def work(f):\n    object()\n    property(f)\n" ++
            "    staticmethod(f)\n    classmethod(f)\n",
        4,
    );

    try expect_count(.python, "class Table(Base):\n    def work(self):\n        super()\n", 1);

    try testing.expect_quiet(
        @This(),
        .python,
        "class Table(Base):\n" ++
            "    def __init__(self):\n        super().__init__()\n        super().save()\n",
    );
}

test {
    _ = @import("check_return_value_test.zig");
    _ = @import("rust_return_values_test.zig");
}
