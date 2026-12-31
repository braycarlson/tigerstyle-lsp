const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Fact = scylla.Front.Fact;
const JsCall = scylla.javascript.Call;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const PythonImport = scylla.python.Import;
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;

const CallHead = struct {
    head: u32,
    index: u32,
};

const JsBindingInit = struct {
    property: ?[]const u8,
    value: JsView,
};

const JsBindingStep = union(enum) {
    found: JsBindingTarget,
    value: JsView,
};

const JsMember = struct {
    name: []const u8,
    object: JsView,
};

const JsPatternPath = struct {
    property: ?[]const u8,
    slot: ?u32,
    top: JsView,
};

const JsTarget = union(enum) {
    execution: Span,
    none,
    timer: Span,
};

const JsBindingTarget = union(enum) {
    execution,
    host,
    none,
    timer,
    vm_member: []const u8,
    vm_module,
};

const PyResolvedKind = enum {
    instance,
    namespace_dictionary,
    none,
    path,
};

const PyResolved = struct {
    builder: PathBuilder = .{},
    kind: PyResolvedKind = .none,

    fn slice(resolved: *const PyResolved) ?[]const u8 {
        assert(resolved.builder.length <= path_bytes_max);

        if (resolved.kind == .none) return null;
        return resolved.builder.slice();
    }
};

const PyNameStep = union(enum) {
    done,
    follow: PythonView,
    none,
};

const PyStep = union(enum) {
    attribute: []const u8,
    call_instance,
    dictionary_lookup: []const u8,
    to_dictionary,
};

const Imports = struct {
    alias_count: u32,
    aliases: [import_count_max]Alias,
    member_count: u32,
    members: [import_count_max][]const u8,

    const Alias = struct {
        module: []const u8,
        name: []const u8,
    };

    fn of(context: *const Context) Imports {
        var imports: Imports = .{
            .alias_count = 0,
            .aliases = undefined,
            .member_count = 0,
            .members = undefined,
        };

        if (context.front.language != .python) return imports;

        for (context.tokens, 0..) |token, position| {
            const index: u32 = @intCast(position);

            if (!token.is_keyword(.import)) continue;

            const text = context.text(token);

            if (std.mem.eql(u8, text, from_word)) imports.members_collect(context, index);
            if (std.mem.eql(u8, text, import_word)) imports.aliases_collect(context, index);
        }

        assert(imports.alias_count <= import_count_max);
        assert(imports.member_count <= import_count_max);

        return imports;
    }

    fn members_collect(imports: *Imports, context: *const Context, from: u32) void {
        assert(from < context.tokens.len);

        const keyword = import_keyword_after(context, from) orelse return;

        assert(keyword > from + 1);

        const first = context.tokens[from + 1];
        const last = context.tokens[keyword - 1];
        const module = context.source[first.offset..last.end()];
        const end = stream.statement_end(context.tokens, keyword + 1);

        for (keyword + 1..end) |position| {
            const index: u32 = @intCast(position);
            const token = context.tokens[index];

            if (token.kind != .identifier) continue;
            if (!opens_an_import_entry(context, index)) continue;

            const member = context.text(token);
            if (!watched(context, &.{ .member = member, .module = module })) continue;
            if (imports.member_count == import_count_max) return;

            const bound = alias_after(context, .{ .end = end, .last = index }) orelse member;

            imports.members[imports.member_count] = bound;
            imports.member_count += 1;
        }
    }

    fn aliases_collect(imports: *Imports, context: *const Context, keyword: u32) void {
        assert(keyword < context.tokens.len);

        if (!safety.follows_a_statement_or_header(context, keyword)) return;

        const tokens = context.tokens;
        const end = stream.statement_end(tokens, keyword + 1);

        for (keyword + 1..end) |position| {
            const start: u32 = @intCast(position);

            if (tokens[start].kind != .identifier) continue;
            if (!opens_an_import_entry(context, start)) continue;

            const last = dotted_path_end(context, .{ .end = end, .start = start });
            const name = alias_after(context, .{ .end = end, .last = last }) orelse continue;
            const module = context.source[tokens[start].offset..tokens[last].end()];
            if (!watches_the_module(context, module)) continue;
            if (imports.alias_count == import_count_max) return;

            imports.aliases[imports.alias_count] = .{ .module = module, .name = name };
            imports.alias_count += 1;
        }
    }

    fn binds_a_member(imports: *const Imports, name: []const u8) bool {
        assert(imports.member_count <= import_count_max);
        assert(name.len > 0);

        for (imports.members[0..imports.member_count]) |member| {
            if (std.mem.eql(u8, member, name)) return true;
        }

        return false;
    }

    fn module_of(imports: *const Imports, name: []const u8) ?[]const u8 {
        assert(imports.alias_count <= import_count_max);
        assert(name.len > 0);

        for (imports.aliases[0..imports.alias_count]) |alias| {
            if (std.mem.eql(u8, alias.name, name)) return alias.module;
        }

        return null;
    }
};

const PathBuilder = struct {
    buffer: [path_bytes_max]u8 = undefined,
    length: u32 = 0,
    overflowed: bool = false,

    fn append_segment(builder: *PathBuilder, segment: []const u8) void {
        assert(segment.len > 0);
        assert(builder.length <= path_bytes_max);

        if (builder.overflowed) return;

        const separator: u32 = if (builder.length > 0) 1 else 0;
        const needed = @as(usize, separator) + segment.len;

        if (needed > path_bytes_max - builder.length) {
            builder.overflowed = true;

            return;
        }

        if (separator == 1) {
            builder.buffer[builder.length] = '.';
            builder.length += 1;
        }

        @memcpy(builder.buffer[builder.length..][0..segment.len], segment);
        builder.length += @intCast(segment.len);
    }

    fn slice(builder: *const PathBuilder) ?[]const u8 {
        assert(builder.length <= path_bytes_max);

        if (builder.overflowed) return null;
        if (builder.length == 0) return null;

        assert(builder.buffer[0] != '.');

        return builder.buffer[0..builder.length];
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 10: \"All code must be checked daily with at least one, but " ++
                "preferably more than one, state-of-the-art static source code analyzer and " ++
                "should pass the analyses with zero warnings.\"",
        },
    },
    .code = "TS007",
    .default_on = true,
    .description = "Code is not built and run at runtime, because nothing can be checked before " ++
        "it executes.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-dynamic-exec",
    .severity = .@"error",
    .summary = "Code must not be built and executed at runtime",
    .url = "",
};

const alias_word = "as";
const dotted_segment_count_max: u32 = 16;

const extra_python_paths = [_][]const u8{
    "cProfile.Profile.run",
    "cProfile.Profile.runctx",
    "cProfile.Profile.runeval",
    "cProfile.run",
    "cProfile.runctx",
    "code.InteractiveConsole.push",
    "code.InteractiveConsole.runcode",
    "code.InteractiveConsole.runsource",
    "code.InteractiveInterpreter.runcode",
    "code.InteractiveInterpreter.runsource",
    "code.compile_command",
    "codeop.compile_command",
    "django.utils.module_loading.import_string",
    "imp.load_module",
    "imp.load_source",
    "importlib.reload",
    "pdb.Pdb.run",
    "pdb.Pdb.runctx",
    "pdb.Pdb.runeval",
    "pdb.run",
    "pdb.runctx",
    "pdb.runeval",
    "profile.Profile.run",
    "profile.Profile.runctx",
    "profile.Profile.runeval",
    "profile.run",
    "profile.runctx",
    "runpy.run_module",
    "runpy.run_path",
    "timeit.Timer.autorange",
    "timeit.Timer.repeat",
    "timeit.Timer.timeit",
    "timeit.repeat",
    "timeit.timeit",
};

const from_word = "from";
const import_count_max: u32 = 32;
const import_word = "import";
const js_alias_depth_max: u32 = 8;
const js_call_methods = [_][]const u8{ "apply", "bind", "call" };
const js_constructor_member = "constructor";
const js_create_require_name = "createRequire";
const js_default_member = "default";
const js_eval_name = "eval";
const js_execution_names = [_][]const u8{ "Function", "eval" };
const js_host_names = [_][]const u8{ "global", "globalThis", "self", "window" };
const js_module_modules = [_][]const u8{ "module", "node:module" };
const js_module_names = [_][]const u8{ "Module", "module" };
const js_pattern_depth_max: u32 = 8;
const js_promise_all_member = "all";
const js_promise_name = "Promise";
const js_proto_owners = [_][]const u8{ "Object", "Reflect" };
const js_require_name = "require";
const js_resolve_step_max: u32 = js_alias_depth_max * 3;
const js_settling_members = [_][]const u8{ "catch", "finally" };
const js_then_member = "then";
const js_timer_names = [_][]const u8{ "execScript", "setInterval", "setTimeout" };

const js_vm_members = [_][]const u8{
    "Script",
    "SourceTextModule",
    "compileFunction",
    "runInContext",
    "runInNewContext",
    "runInThisContext",
};

const js_vm_modules = [_][]const u8{ "node:vm", "vm" };
const message = "the call builds and runs code at runtime";
const paren_peel_max: u32 = 32;
const path_bytes_max: u32 = 256;
const py_alias_depth_max: u32 = 8;
const py_resolve_depth_max: u32 = 16;
const python_builtins_dunder = "__builtins__";
const python_builtins_module = "builtins";
const python_dictionary_attribute = "__dict__";
const python_execution_methods = [_][]const u8{ "exec_module", "load_module" };
const python_getattr_name = "getattr";

const python_timeit_direct_paths = [_][]const u8{
    "timeit.repeat",
    "timeit.timeit",
};

const python_timeit_timer_paths = [_][]const u8{
    "timeit.Timer.autorange",
    "timeit.Timer.repeat",
    "timeit.Timer.timeit",
};

const python_namespace_function = "vars";

pub fn run(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;

    assert(tokens.len <= std.math.maxInt(u32));

    const scripted = context.front.language == .javascript or context.front.language == .typescript;

    if (scripted) {
        javascript_run(context, sink);

        return;
    }

    if (context.front.language == .python) {
        switch (context.front.bindings()) {
            .python => |semantic| {
                python_run(context, semantic, sink);

                return;
            },
            .empty => {},
            else => unreachable,
        }
    }

    const imports: ?Imports = imports: {
        if (context.front.language != .python) break :imports null;

        break :imports Imports.of(context);
    };

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.kind != .identifier) continue;
        if (declares_its_name(context, index)) continue;

        const called = called: {
            if (index + 1 >= tokens.len) break :called false;

            break :called tokens[index + 1].is_punctuation(.paren_open);
        };

        const head = if (called)
            dynamic_head(context, if (imports) |*held| held else null, index)
        else
            dynamic_comma_head(context, index);

        const anchor = head orelse continue;

        assert(anchor.end() <= context.source.len);

        sink.report(anchor, message);
    }
}

fn javascript_run(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const node = calls.next() orelse break;
        const anchor = javascript_call_anchor(context, node.javascript) orelse continue;

        assert(anchor.end() <= context.source.len);

        sink.report(anchor, message);
    }

    javascript_report_value_references(context, sink);
}

fn javascript_report_value_references(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);

    const semantic = switch (context.front.bindings()) {
        .javascript => |held| held,
        .empty => return,
        else => unreachable,
    };

    for (0..semantic.reference_count()) |position| {
        const reference = semantic.reference_at(@intCast(position));
        if (reference.context != .load) continue;
        if (reference.namespace != .value) continue;

        switch (reference.resolution) {
            .bound => |bound| if (!js_is_ambient(context, bound)) continue,
            .builtin, .external, .maybe, .unresolved => {},
        }

        const name = context.span_text(reference.name);
        if (!std.mem.eql(u8, name, js_eval_name)) continue;
        if (reference.node >= context.front.node_count()) continue;

        const node = context.view(reference.node).javascript;
        switch (node.kind()) {
            .identifier_node, .shorthand_property_identifier => {},
            else => continue,
        }

        if (js_reference_is_safe_or_handled(node)) continue;

        assert(reference.name.end() <= context.source.len);

        sink.report(reference.name, message);
    }

    for (context.front.nodes_of(.expression)) |node_index| {
        const node = context.view(node_index).javascript;

        if (node.kind() != .member_expression) {
            if (node.kind() != .subscript_expression) continue;
        }

        const access = js_member_access(context, node) orelse continue;
        if (!std.mem.eql(u8, access.name, js_eval_name)) continue;

        const host_span = js_host_anchor(context, access.object) orelse continue;
        if (js_reference_is_safe_or_handled(node)) continue;

        assert(host_span.end() <= context.source.len);

        sink.report(host_span, message);
    }
}

fn js_reference_is_safe_or_handled(target: JsView) bool {
    assert(target.kind() == .identifier_node or
        target.kind() == .shorthand_property_identifier or
        target.kind() == .member_expression or
        target.kind() == .subscript_expression);
    assert(target.index() < target.node_count());

    var current = target;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => {
                current = parent;

                continue;
            },
            .sequence_expression => {
                const last = parent.children().last() orelse return false;
                if (last.index() != current.index()) return false;

                current = parent;

                continue;
            },
            else => return js_reference_parent_is_safe(&.{ .child = current, .parent = parent }),
        }
    }

    return false;
}

fn js_reference_parent_is_safe(options: *const struct { child: JsView, parent: JsView }) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.child.index() < options.child.node_count());

    switch (options.parent.kind()) {
        .call_expression, .new_expression => {
            const call = options.parent.as_call() orelse return false;
            const callee = call.callee() orelse return false;
            return callee.index() == options.child.index();
        },
        .member_expression, .subscript_expression => {
            const member = options.parent.as_member() orelse return false;
            const object = member.object() orelse return false;
            return object.index() == options.child.index();
        },
        .unary_expression => return options.parent.holds(.typeof_keyword),
        .binary_expression => return options.parent.holds(.instanceof_keyword) or
            options.parent.holds(.in_keyword) or
            options.parent.holds(.equal_equal) or
            options.parent.holds(.equal_equal_equal) or
            options.parent.holds(.bang_equal) or
            options.parent.holds(.bang_equal_equal),
        .type_query => return true,
        else => return false,
    }
}

fn javascript_call_anchor(context: *const Context, call_node: JsView) ?Span {
    assert(call_node.kind() == .call_expression or call_node.kind() == .new_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return null;
    const callee = js_unwrap_callee(call.callee() orelse return null);

    if (call_node.kind() == .call_expression) {
        if (callee.kind() == .import_node) {
            var arguments = call.arguments();
            const first = js_unwrap_expression(arguments.next() orelse return null);
            if (js_is_static_string(first)) return null;
            return callee.span();
        }
    }

    if (call_node.kind() == .call_expression) {
        if (js_indirect_call_anchor(context, call, callee)) |anchor| return anchor;
    }

    return switch (js_classify_target(context, callee)) {
        .execution => |span| span,
        .timer => |span| timer_anchor(call, span),
        .none => js_dynamic_require_anchor(context, call, &.{
            .call_node = call_node,
            .callee = callee,
        }),
    };
}

fn js_indirect_call_anchor(context: *const Context, call: JsCall, callee: JsView) ?Span {
    assert(callee.index() < callee.node_count());
    assert(context.source.len <= std.math.maxInt(u32));
    assert(callee.span().end() <= call.view.span().end());

    const access = js_member_access(context, callee) orelse return null;
    if (!scan.word_in(&js_call_methods, access.name)) return null;

    const target = js_unwrap_callee(access.object);

    return switch (js_classify_target(context, target)) {
        .execution => |span| span,
        .timer => |span| indirect_timer_anchor(call, span, std.mem.eql(u8, access.name, "apply")),
        .none => null,
    };
}

fn timer_anchor(call: JsCall, anchor: Span) ?Span {
    assert(anchor.length > 0);
    assert(call.view.index() < call.view.node_count());

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return null);
    if (!js_is_evaluated_string(first)) return null;
    return anchor;
}

fn indirect_timer_anchor(call: JsCall, anchor: Span, is_apply: bool) ?Span {
    assert(anchor.length > 0);
    assert(call.view.index() < call.view.node_count());

    var arguments = call.arguments();
    _ = arguments.next() orelse return null;

    const second = js_unwrap_expression(arguments.next() orelse return null);

    if (!is_apply) {
        if (!js_is_evaluated_string(second)) return null;
        return anchor;
    }

    if (second.kind() != .array) return null;

    const first = js_unwrap_expression(second.child_first() orelse return null);
    if (!js_is_evaluated_string(first)) return null;
    return anchor;
}

fn js_dynamic_require_anchor(
    context: *const Context,
    call: JsCall,
    options: *const struct { call_node: JsView, callee: JsView },
) ?Span {
    assert(options.callee.index() < options.callee.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (options.call_node.kind() != .call_expression) return null;
    if (options.callee.kind() != .identifier_node) return null;
    if (!std.mem.eql(u8, options.callee.text(context.source), js_require_name)) return null;
    if (js_bound_of_ident(context, options.callee) != null) return null;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return null);
    if (js_is_static_require_argument(first)) return null;
    return options.callee.span();
}

fn js_is_static_require_argument(node: JsView) bool {
    assert(node.index() < node.node_count());

    if (js_is_static_string(node)) return true;
    if (node.kind() != .array) return false;

    var children = node.children();

    for (0..children.remaining) |_| {
        const element = children.next() orelse break;
        if (!js_is_static_string(js_unwrap_expression(element))) return false;
    }

    return true;
}

fn js_classify_target(context: *const Context, callee: JsView) JsTarget {
    assert(callee.index() < callee.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (callee.kind() == .identifier_node) return js_classify_identifier(context, callee);

    const access = js_member_access(context, callee) orelse return .none;
    const object = js_unwrap_expression(access.object);

    if (js_host_anchor(context, object)) |host_span| {
        if (scan.word_in(&js_execution_names, access.name)) return .{ .execution = host_span };
        if (scan.word_in(&js_timer_names, access.name)) return .{ .timer = host_span };
    }

    if (std.mem.eql(u8, access.name, js_constructor_member)) {
        if (js_expression_is_function_or_prototype(context, object)) {
            return .{ .execution = js_head_span(object) };
        }
    }

    if (!scan.word_in(&js_vm_members, access.name)) return .none;

    if (object.kind() == .identifier_node) {
        if (!js_identifier_is_vm_module(context, object)) return .none;
        return .{ .execution = object.span() };
    }

    if (js_expression_vm_load_anchor(context, object)) |span| return .{ .execution = span };
    const member_none: ?[]const u8 = null;
    if (js_resolve_expression(context, object, member_none) != .vm_module) return .none;
    return .{ .execution = js_head_span(object) };
}

fn js_classify_identifier(context: *const Context, ident: JsView) JsTarget {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    if (js_bound_of_ident(context, ident)) |bound| {
        return switch (js_resolve_binding(context, bound)) {
            .execution => .{ .execution = ident.span() },
            .timer => .{ .timer = ident.span() },
            .vm_member => |member| if (scan.word_in(&js_vm_members, member))
                .{ .execution = ident.span() }
            else
                .none,
            .host, .none, .vm_module => .none,
        };
    }

    const name = ident.text(context.source);
    if (scan.word_in(&js_execution_names, name)) return .{ .execution = ident.span() };
    if (scan.word_in(&js_timer_names, name)) return .{ .timer = ident.span() };
    return .none;
}

fn js_host_anchor(context: *const Context, root: JsView) ?Span {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = root;

    for (0..js_alias_depth_max) |_| {
        current = js_unwrap_expression(current);

        if (current.kind() == .identifier_node) {
            if (js_bound_of_ident(context, current)) |bound| {
                if (js_resolve_binding(context, bound) == .host) return current.span();
                return null;
            }

            if (scan.word_in(&js_host_names, current.text(context.source))) return current.span();
            return null;
        }

        const access = js_member_access(context, current) orelse return null;
        if (!scan.word_in(&js_host_names, access.name)) return null;

        current = access.object;
    }

    return null;
}

fn js_head_span(root: JsView) Span {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..paren_peel_max) |_| {
        current = js_unwrap_expression(current);

        if (current.kind() == .await_expression) {
            current = current.child_first() orelse break;

            continue;
        }

        if (current.as_call()) |call| {
            current = call.callee() orelse break;

            continue;
        }

        if (current.as_member()) |member| {
            current = member.object() orelse break;

            continue;
        }

        break;
    }

    if (current.kind() == .identifier_node) return current.span();
    return current.token_at(current.token_start()).span();
}

fn js_expression_is_function_or_prototype(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const current = js_unwrap_expression(root);

    if (js_is_function_literal(current)) return true;
    if (js_call_is_get_prototype_of_function(context, current)) return true;

    if (current.kind() != .identifier_node) return false;

    const bound = js_bound_of_ident(context, current) orelse return false;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const declaration = context.view(binding.node).javascript;

    if (declaration.parent()) |parent| {
        const declares_function = parent.kind() == .function_declaration or
            parent.kind() == .generator_function_declaration;

        if (declares_function) {
            return true;
        }
    }

    const init = js_binding_initializer(context, bound) orelse return false;
    if (init.property != null) return false;

    const rhs = js_unwrap_expression(init.value);
    return js_is_function_literal(rhs) or js_call_is_get_prototype_of_function(context, rhs);
}

fn js_is_function_literal(node: JsView) bool {
    assert(node.index() < node.node_count());

    const literal = switch (node.kind()) {
        .arrow_function, .function_expression, .generator_function => true,
        else => false,
    };

    if (node.kind() == .arrow_function) assert(literal);

    return literal;
}

fn js_call_is_get_prototype_of_function(context: *const Context, node: JsView) bool {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (node.kind() != .call_expression) return false;

    const call = node.as_call() orelse return false;
    const callee = js_unwrap_expression(call.callee() orelse return false);
    const access = js_member_access(context, callee) orelse return false;
    if (!std.mem.eql(u8, access.name, "getPrototypeOf")) return false;

    const owner = js_unwrap_expression(access.object);
    if (owner.kind() != .identifier_node) return false;
    if (js_bound_of_ident(context, owner) != null) return false;
    if (!scan.word_in(&js_proto_owners, owner.text(context.source))) return false;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return false);
    if (js_is_function_literal(first)) return true;
    if (first.kind() != .identifier_node) return false;

    const bound = js_bound_of_ident(context, first) orelse return false;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const declaration = context.view(binding.node).javascript;

    if (declaration.parent()) |parent| {
        const declares_function = parent.kind() == .function_declaration or
            parent.kind() == .generator_function_declaration;

        if (declares_function) {
            return true;
        }
    }

    const init = js_binding_initializer(context, bound) orelse return false;
    if (init.property != null) return false;
    return js_is_function_literal(js_unwrap_expression(init.value));
}

fn js_identifier_is_vm_module(context: *const Context, ident: JsView) bool {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    const bindings = context.front.bindings();

    if (bindings.reference_bound_named(ident.span())) |reference| {
        const bound = bindings.reference_at(reference).resolution.bound;
        return js_resolve_binding(context, bound) == .vm_module;
    }

    return std.mem.eql(u8, ident.text(context.source), "vm");
}

fn js_resolve_binding(context: *const Context, bound: u32) JsBindingTarget {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(bound < context.front.bindings().count());

    var wanted_member: ?[]const u8 = null;

    return switch (js_step_through_binding(context, bound, &wanted_member)) {
        .found => |target| target,
        .value => |value| js_resolve_expression(context, value, wanted_member),
    };
}

fn js_resolve_expression(
    context: *const Context,
    start: JsView,
    member: ?[]const u8,
) JsBindingTarget {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(start.index() < start.node_count());
    if (member) |name| assert(name.len <= context.source.len);

    var current = start;
    var wanted_member = member;

    for (0..js_resolve_step_max) |_| {
        current = js_settled_expression(context, current);

        if (js_resolve_rhs_direct(context, current, wanted_member)) |target| return target;

        if (js_member_access(context, current)) |access| {
            if (!std.mem.eql(u8, access.name, js_default_member)) {
                if (wanted_member != null) return .none;

                wanted_member = access.name;
            }

            current = access.object;

            continue;
        }

        if (current.kind() != .identifier_node) return .none;

        const bound = js_bound_of_ident(context, current) orelse return .none;

        switch (js_step_through_binding(context, bound, &wanted_member)) {
            .found => |target| return target,
            .value => |value| current = value,
        }
    }

    return .none;
}

fn js_step_through_binding(
    context: *const Context,
    bound: u32,
    wanted_member: *?[]const u8,
) JsBindingStep {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(bound < context.front.bindings().count());

    if (js_import_fact_for_binding(context, bound)) |fact| {
        const vm_target = js_vm_binding_from_fact(context, fact, wanted_member.*);
        if (vm_target != .none) return .{ .found = vm_target };
        return .{ .found = js_host_binding_from_fact(context, bound, fact, wanted_member.*) };
    }

    const init = js_binding_initializer(context, bound) orelse return .{ .found = .none };

    if (init.property) |property| {
        if (!std.mem.eql(u8, property, js_default_member)) {
            if (wanted_member.* != null) return .{ .found = .none };

            wanted_member.* = property;
        }
    }

    return .{ .value = init.value };
}

fn js_settled_expression(context: *const Context, root: JsView) JsView {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = root;

    for (0..paren_peel_max) |_| {
        current = js_unwrap_expression(current);

        current = switch (current.kind()) {
            .await_expression => current.child_first() orelse break,
            .call_expression => js_promised_value(context, current) orelse break,
            else => break,
        };
    }

    return current;
}

fn js_promised_value(context: *const Context, call_node: JsView) ?JsView {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return null;
    const callee = js_unwrap_expression(call.callee() orelse return null);
    const access = js_member_access(context, callee) orelse return null;
    if (scan.word_in(&js_settling_members, access.name)) return access.object;
    if (!std.mem.eql(u8, access.name, js_then_member)) return null;

    var arguments = call.arguments();
    const callback = js_unwrap_expression(arguments.next() orelse return null);
    if (!js_is_function_literal(callback)) return null;
    if (callback.kind() == .generator_function) return null;

    const function = callback.as_function() orelse return null;
    const body = function.body() orelse return null;
    if (body.kind() != .statement_block) return body;

    const last = body.children().last() orelse return null;
    if (last.kind() != .return_statement) return null;
    return last.child_first();
}

fn js_resolve_rhs_direct(
    context: *const Context,
    rhs: JsView,
    wanted_member: ?[]const u8,
) ?JsBindingTarget {
    assert(rhs.index() < rhs.node_count());
    assert(context.source.len <= std.math.maxInt(u32));
    if (wanted_member) |member| assert(member.len <= context.source.len);

    if (js_expression_vm_load_anchor(context, rhs) != null) {
        return if (wanted_member) |member| .{ .vm_member = member } else .vm_module;
    }

    if (wanted_member) |member| {
        if (std.mem.eql(u8, member, js_constructor_member)) {
            if (js_expression_is_function_or_prototype(context, rhs)) return .execution;
        }

        if (js_is_unbound_host_chain(context, rhs)) {
            if (scan.word_in(&js_execution_names, member)) return .execution;
            if (scan.word_in(&js_timer_names, member)) return .timer;
            if (scan.word_in(&js_host_names, member)) return .host;
        }

        return null;
    }

    if (rhs.kind() == .identifier_node) {
        if (js_bound_of_ident(context, rhs) == null) {
            const name = rhs.text(context.source);
            if (scan.word_in(&js_execution_names, name)) return .execution;
            if (scan.word_in(&js_timer_names, name)) return .timer;
            if (scan.word_in(&js_host_names, name)) return .host;
        }
    }

    if (js_is_unbound_host_chain(context, rhs)) return .host;
    return null;
}

fn js_is_unbound_host_chain(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = root;

    for (0..js_alias_depth_max) |_| {
        current = js_unwrap_expression(current);

        if (current.kind() == .identifier_node) {
            if (js_bound_of_ident(context, current) != null) return false;
            return scan.word_in(&js_host_names, current.text(context.source));
        }

        const access = js_member_access(context, current) orelse return false;
        if (!scan.word_in(&js_host_names, access.name)) return false;

        current = access.object;
    }

    return false;
}

fn js_vm_binding_from_fact(
    context: *const Context,
    fact: Fact,
    wanted_member: ?[]const u8,
) JsBindingTarget {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(fact.specifier.end() <= context.source.len);

    if (!js_is_vm_specifier(context.span_text(fact.specifier))) return .none;

    return switch (fact.kind) {
        .import_default, .import_namespace => if (wanted_member) |member|
            .{ .vm_member = member }
        else
            .vm_module,
        .import_dynamic => blk: {
            const remote = fact.remote_span() orelse break :blk if (wanted_member) |member|
                .{ .vm_member = member }
            else
                .vm_module;

            const member = safety.unquoted(context.span_text(remote));

            if (std.mem.eql(u8, member, js_default_member)) {
                break :blk if (wanted_member) |wanted| .{ .vm_member = wanted } else .vm_module;
            }

            if (wanted_member != null) break :blk .none;
            break :blk .{ .vm_member = member };
        },
        .import_named => blk: {
            if (wanted_member != null) break :blk .none;

            const remote = fact.remote_span() orelse break :blk .none;
            const member = safety.unquoted(context.span_text(remote));

            break :blk .{ .vm_member = member };
        },
        else => .none,
    };
}

fn js_host_binding_from_fact(
    context: *const Context,
    bound: u32,
    fact: Fact,
    wanted_member: ?[]const u8,
) JsBindingTarget {
    assert(fact.kind.imports());
    if (wanted_member) |member| assert(member.len <= context.source.len);

    const bindings = context.front.bindings();

    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(bound < bindings.count());

    const local_name = bindings.at(bound).name.text(context.source);

    const is_host = switch (fact.kind) {
        .import_named => blk: {
            if (scan.word_in(&js_host_names, local_name)) break :blk true;

            const remote = fact.remote_span() orelse break :blk false;
            const remote_name = safety.unquoted(context.span_text(remote));

            break :blk scan.word_in(&js_host_names, remote_name);
        },
        .import_default, .import_namespace => scan.word_in(&js_host_names, local_name),
        else => false,
    };

    if (!is_host) return .none;

    if (wanted_member) |member| {
        if (scan.word_in(&js_execution_names, member)) return .execution;
        if (scan.word_in(&js_timer_names, member)) return .timer;
        if (scan.word_in(&js_host_names, member)) return .host;
        return .none;
    }

    return .host;
}

fn js_bound_of_ident(context: *const Context, ident: JsView) ?u32 {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(ident.span()) orelse return null;
    const bound = bindings.reference_at(reference).resolution.bound;
    if (js_is_ambient(context, bound)) return null;
    return bound;
}

fn js_is_ambient(context: *const Context, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (context.front.language != .typescript) return false;

    const node = bindings.at(bound).node;
    if (node >= context.front.node_count()) return false;

    var current = context.view(node).javascript;

    for (0..scylla.limits.parse_depth_max) |_| {
        if (current.kind() == .ambient_declaration) return true;

        current = current.parent() orelse return false;
    }

    return false;
}

fn js_binding_initializer(context: *const Context, bound: u32) ?JsBindingInit {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());
    assert(context.front.node_count() <= std.math.maxInt(u32));

    const binding = bindings.at(bound);
    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).javascript;
    const parent = node.parent() orelse return null;

    if (parent.kind() == .variable_declarator) {
        const declarator = parent.as_declarator() orelse return null;
        const target = declarator.target() orelse return null;
        if (target.index() != node.index()) return null;

        if (declarator.value()) |value| {
            const unwrapped = js_unwrap_expression(value);

            if (unwrapped.kind() != .null) {
                if (unwrapped.kind() != .undefined) return .{ .property = null, .value = value };
            }
        }

        if (js_assigned_value_of_binding(context, bound)) |value| {
            return .{ .property = null, .value = value };
        }

        return null;
    }

    const path = js_pattern_path(context, node) orelse return null;
    const value = js_pattern_source(context, path.top) orelse return null;
    const slot = path.slot orelse return .{ .property = path.property, .value = value };
    const element = js_element_at(context, value, slot) orelse return null;

    return .{ .property = path.property, .value = element };
}

fn js_pattern_path(context: *const Context, node: JsView) ?JsPatternPath {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var path: JsPatternPath = .{ .property = null, .slot = null, .top = node };

    for (0..js_pattern_depth_max) |_| {
        const child = path.top;
        const parent = child.parent() orelse return null;

        switch (parent.kind()) {
            .assignment_pattern, .object_assignment_pattern => {
                const target = parent.child_first() orelse return null;
                if (target.index() != child.index()) return null;
            },
            .pair_pattern => {
                if (path.slot != null) return null;

                const key = parent.child_first() orelse return null;
                const name = js_pattern_key_name(context, key) orelse return null;
                if (!js_property_add(&path, name)) return null;
            },
            .object_pattern => if (child.kind() != .pair_pattern) {
                if (!js_is_shorthand_target(child)) return null;
                if (!js_property_add(&path, js_shorthand_name(context, child))) return null;
            },
            .array_pattern => {
                if (path.slot != null) return null;
                if (child.kind() == .rest_pattern) return null;

                path.slot = js_slot_of(&.{ .child = child, .list = parent });
            },
            else => return path,
        }

        path.top = parent;
    }

    return null;
}

fn js_property_add(path: *JsPatternPath, name: []const u8) bool {
    assert(path.top.index() < path.top.node_count());
    assert(name.len <= std.math.maxInt(u32));

    if (path.slot != null) return false;

    if (path.property) |held| {
        if (std.mem.eql(u8, name, js_default_member)) return true;
        if (!std.mem.eql(u8, held, js_default_member)) return false;
    }

    path.property = name;

    return true;
}

fn js_is_shorthand_target(node: JsView) bool {
    assert(node.index() < node.node_count());

    if (node.kind() == .shorthand_property_identifier_pattern) return true;
    if (node.kind() != .object_assignment_pattern) return false;

    const target = node.child_first() orelse return false;

    assert(target.index() > node.index());

    return target.kind() == .shorthand_property_identifier_pattern;
}

fn js_shorthand_name(context: *const Context, node: JsView) []const u8 {
    assert(js_is_shorthand_target(node));
    assert(node.span().end() <= context.source.len);

    if (node.kind() == .shorthand_property_identifier_pattern) return node.text(context.source);
    return node.child_first().?.text(context.source);
}

fn js_pattern_source(context: *const Context, top: JsView) ?JsView {
    assert(top.index() < top.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const parent = top.parent() orelse return null;

    if (parent.kind() == .variable_declarator) {
        const declarator = parent.as_declarator() orelse return null;
        return declarator.value();
    }

    const function = js_first_parameter_owner(top) orelse return null;

    return js_then_receiver_of_callback(context, function);
}

fn js_slot_of(options: *const struct { child: JsView, list: JsView }) u32 {
    assert(options.list.kind() == .array or options.list.kind() == .array_pattern);
    assert(options.child.index() > options.list.index());

    const start = options.child.span().offset;
    var positions = options.list.positions();
    var slot: u32 = 0;

    for (0..options.list.token_count()) |_| {
        const position = positions.next() orelse break;
        if (options.list.token_at(position).offset >= start) break;
        if (options.list.token_kind(position) == .comma) slot += 1;
    }

    assert(slot < options.list.token_count());

    return slot;
}

fn js_element_at(context: *const Context, value: JsView, slot: u32) ?JsView {
    assert(value.index() < value.node_count());
    assert(slot < value.node_count());

    const settled = js_settled_expression(context, value);

    const list = if (settled.kind() == .array)
        settled
    else
        js_promise_all_list(context, settled) orelse return null;

    var elements = list.children();

    for (0..elements.remaining) |_| {
        const element = elements.next() orelse return null;
        if (element.kind() == .spread_element) return null;
        if (js_slot_of(&.{ .child = element, .list = list }) == slot) return element;
    }

    return null;
}

fn js_promise_all_list(context: *const Context, node: JsView) ?JsView {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (node.kind() != .call_expression) return null;

    const call = node.as_call() orelse return null;
    const callee = js_unwrap_expression(call.callee() orelse return null);
    const access = js_member_access(context, callee) orelse return null;
    if (!std.mem.eql(u8, access.name, js_promise_all_member)) return null;

    const owner = js_unwrap_expression(access.object);
    if (owner.kind() != .identifier_node) return null;
    if (!std.mem.eql(u8, owner.text(context.source), js_promise_name)) return null;
    if (js_bound_of_ident(context, owner) != null) return null;

    var arguments = call.arguments();
    const list = js_unwrap_expression(arguments.next() orelse return null);
    if (list.kind() != .array) return null;
    return list;
}

fn js_first_parameter_owner(parameter_in: JsView) ?JsView {
    assert(parameter_in.index() < parameter_in.node_count());

    var parameter = parameter_in;

    for (0..4) |_| {
        const parent = parameter.parent() orelse return null;

        switch (parent.kind()) {
            .assignment_pattern, .optional_parameter, .required_parameter => parameter = parent,
            .formal_parameters => {
                const first = parent.child_first() orelse return null;
                if (first.index() != parameter.index()) return null;

                const fn_node = parent.parent() orelse return null;

                if (fn_node.kind() != .arrow_function) {
                    if (fn_node.kind() != .function_expression) return null;
                }

                return fn_node;
            },
            .arrow_function => {
                const first = parent.child_first() orelse return null;
                if (first.index() != parameter.index()) return null;
                return parent;
            },
            else => return null,
        }
    }

    return null;
}

fn js_then_receiver_of_callback(context: *const Context, fn_node: JsView) ?JsView {
    assert(fn_node.kind() == .arrow_function or fn_node.kind() == .function_expression);
    assert(fn_node.index() < fn_node.node_count());

    var current = fn_node;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => current = parent,
            .arguments => {
                const call_node = parent.parent() orelse return null;
                if (call_node.kind() != .call_expression) return null;

                const call = call_node.as_call() orelse return null;
                var arguments = call.arguments();
                const first = arguments.next() orelse return null;
                if (first.index() != current.index()) return null;

                const callee = js_unwrap_expression(call.callee() orelse return null);
                const access = js_member_access(context, callee) orelse return null;
                if (!std.mem.eql(u8, access.name, js_then_member)) return null;
                return access.object;
            },
            else => return null,
        }
    }

    return null;
}

fn js_pattern_key_name(context: *const Context, key: JsView) ?[]const u8 {
    assert(key.index() < key.node_count());
    assert(key.span().end() <= context.source.len);

    return switch (key.kind()) {
        .identifier_node, .property_identifier => key.text(context.source),
        .string_node, .template_string => js_static_string_text(context, key),
        else => null,
    };
}

fn js_assigned_value_of_binding(context: *const Context, bound: u32) ?JsView {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());
    assert(context.front.node_count() <= std.math.maxInt(u32));

    var references = bindings.references_of(bound);

    for (0..references.remaining) |_| {
        const reference = references.next() orelse break;
        if (!reference.is_store) continue;
        if (reference.node >= context.front.node_count()) continue;

        const target = context.view(reference.node).javascript;
        const parent = target.parent() orelse continue;

        switch (parent.kind()) {
            .assignment_expression, .augmented_assignment_expression => {},
            else => continue,
        }

        const lhs = js_unwrap_expression(parent.child_first() orelse continue);
        if (lhs.index() != target.index()) continue;

        const rhs = parent.child_at(1) orelse continue;
        const unwrapped = js_unwrap_expression(rhs);
        if (unwrapped.kind() == .null) continue;
        if (unwrapped.kind() == .undefined) continue;
        return rhs;
    }

    return null;
}

fn js_expression_vm_load_anchor(context: *const Context, expression: JsView) ?Span {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = js_settled_expression(context, expression);

    if (js_member_access(context, current)) |access| {
        if (!std.mem.eql(u8, access.name, js_default_member)) return null;

        current = js_settled_expression(context, access.object);
    }

    if (current.kind() != .call_expression) return null;
    return js_call_vm_load_anchor(context, current);
}

fn js_call_vm_load_anchor(context: *const Context, call_node: JsView) ?Span {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return null;
    const callee = js_unwrap_expression(call.callee() orelse return null);
    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return null);
    const specifier = js_static_string_text(context, first) orelse return null;
    if (!js_is_vm_specifier(specifier)) return null;

    if (callee.kind() == .import_node) return callee.span();
    if (arguments.next() != null) return null;

    if (callee.kind() == .identifier_node) {
        if (js_bound_of_ident(context, callee) == null) {
            if (std.mem.eql(u8, callee.text(context.source), js_require_name)) return callee.span();
            return null;
        }

        if (js_identifier_is_create_require_result(context, callee)) return callee.span();
        return null;
    }

    if (callee.kind() == .call_expression) {
        if (js_call_is_create_require(context, callee)) return callee.span();
    }

    return null;
}

fn js_identifier_is_create_require_result(context: *const Context, ident: JsView) bool {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    var current = js_bound_of_ident(context, ident) orelse return false;

    for (0..js_alias_depth_max) |_| {
        const init = js_binding_initializer(context, current) orelse return false;
        if (init.property != null) return false;

        const rhs = js_unwrap_expression(init.value);
        if (rhs.kind() == .call_expression) return js_call_is_create_require(context, rhs);
        if (rhs.kind() != .identifier_node) return false;

        const next = js_bound_of_ident(context, rhs) orelse return false;
        if (next == current) return false;

        current = next;
    }

    return false;
}

fn js_call_is_create_require(context: *const Context, call_node: JsView) bool {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return false;
    const callee = js_unwrap_expression(call.callee() orelse return false);

    if (callee.kind() == .identifier_node) {
        const bound = js_bound_of_ident(context, callee) orelse {
            return std.mem.eql(u8, callee.text(context.source), js_create_require_name);
        };

        return js_binding_is_create_require(context, bound);
    }

    const access = js_member_access(context, callee) orelse return false;
    if (!std.mem.eql(u8, access.name, js_create_require_name)) return false;

    const owner = js_unwrap_expression(access.object);

    if (owner.kind() == .identifier_node) {
        const bound = js_bound_of_ident(context, owner) orelse {
            return scan.word_in(&js_module_names, owner.text(context.source));
        };

        return js_binding_is_module_namespace(context, bound);
    }

    return js_expression_is_module_namespace(context, owner);
}

fn js_binding_is_create_require(context: *const Context, bound: u32) bool {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(bound < context.front.bindings().count());

    if (js_import_fact_for_binding(context, bound)) |fact| {
        if (fact.kind != .import_named) {
            if (fact.kind != .import_dynamic) return false;
        }

        if (!scan.word_in(&js_module_modules, context.span_text(fact.specifier))) return false;

        const remote = fact.remote_span() orelse return false;
        const member = safety.unquoted(context.span_text(remote));

        return std.mem.eql(u8, member, js_create_require_name);
    }

    const init = js_binding_initializer(context, bound) orelse return false;
    const rhs = js_unwrap_expression(init.value);

    if (init.property) |property| {
        if (!std.mem.eql(u8, property, js_create_require_name)) return false;
        return js_expression_is_module_namespace(context, rhs);
    }

    const access = js_member_access(context, rhs) orelse return false;
    if (!std.mem.eql(u8, access.name, js_create_require_name)) return false;
    return js_expression_is_module_namespace(context, access.object);
}

fn js_expression_is_module_namespace(context: *const Context, expression: JsView) bool {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const current = js_settled_expression(context, expression);
    if (js_expression_loads_module(context, current)) return true;

    if (current.kind() == .identifier_node) {
        const bound = js_bound_of_ident(context, current) orelse return false;
        return js_binding_is_module_namespace(context, bound);
    }

    if (js_member_access(context, current)) |access| {
        if (!std.mem.eql(u8, access.name, js_default_member)) return false;

        const owner = js_unwrap_expression(access.object);
        if (owner.kind() != .identifier_node) return false;

        const bound = js_bound_of_ident(context, owner) orelse return false;
        return js_binding_is_module_namespace(context, bound);
    }

    return false;
}

fn js_binding_is_module_namespace(context: *const Context, start_bound: u32) bool {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(start_bound < context.front.bindings().count());

    var current = start_bound;

    for (0..js_alias_depth_max) |_| {
        if (js_import_fact_for_binding(context, current)) |fact| {
            if (!scan.word_in(&js_module_modules, context.span_text(fact.specifier))) return false;

            return switch (fact.kind) {
                .import_default, .import_namespace => true,
                .import_dynamic => blk: {
                    const remote = fact.remote_span() orelse break :blk true;
                    const member = safety.unquoted(context.span_text(remote));

                    break :blk std.mem.eql(u8, member, js_default_member);
                },
                else => false,
            };
        }

        const init = js_binding_initializer(context, current) orelse return false;

        if (init.property) |property| {
            if (!std.mem.eql(u8, property, js_default_member)) return false;
        }

        if (js_expression_loads_module(context, init.value)) return true;

        var rhs = js_settled_expression(context, init.value);

        if (js_member_access(context, rhs)) |access| {
            if (!std.mem.eql(u8, access.name, js_default_member)) return false;

            rhs = js_settled_expression(context, access.object);
        }

        if (rhs.kind() != .identifier_node) return false;

        const next = js_bound_of_ident(context, rhs) orelse return false;
        if (next == current) return false;

        current = next;
    }

    return false;
}

fn js_expression_loads_module(context: *const Context, expression: JsView) bool {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = js_settled_expression(context, expression);

    if (js_member_access(context, current)) |access| {
        if (!std.mem.eql(u8, access.name, js_default_member)) return false;

        current = js_settled_expression(context, access.object);
    }

    if (current.kind() != .call_expression) return false;

    const call = current.as_call() orelse return false;
    const callee = js_unwrap_expression(call.callee() orelse return false);
    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return false);
    const specifier = js_static_string_text(context, first) orelse return false;
    if (!scan.word_in(&js_module_modules, specifier)) return false;
    if (callee.kind() == .import_node) return true;
    if (callee.kind() != .identifier_node) return false;
    if (js_bound_of_ident(context, callee) != null) return false;
    return std.mem.eql(u8, callee.text(context.source), js_require_name);
}

fn js_import_fact_for_binding(context: *const Context, bound: u32) ?Fact {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(bound < context.front.bindings().count());

    var facts = context.facts_of(bound);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return null;
        if (fact.kind.imports()) return fact.*;
    }

    return null;
}

fn js_is_vm_specifier(specifier: []const u8) bool {
    assert(specifier.len <= std.math.maxInt(u32));
    assert(js_vm_modules.len == 2);

    return scan.word_in(&js_vm_modules, specifier);
}

fn js_unwrap_callee(root: JsView) JsView {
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
            .sequence_expression => current = current.children().last() orelse break,
            else => break,
        }
    }

    assert(current.index() >= root.index());

    return current;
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
    const name = js_static_string_text(context, key) orelse return null;

    return .{
        .name = name,
        .object = object,
    };
}

fn js_static_string_text(context: *const Context, node: JsView) ?[]const u8 {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    return switch (node.kind()) {
        .string_node => safety.unquoted(node.text(context.source)),
        .template_string => blk: {
            var subs = node.children_of(.template_substitution);
            const sub_first = subs.next() orelse break :blk safety.unquoted(
                node.text(context.source),
            );

            if (subs.next() != null) break :blk null;

            const raw = node.text(context.source);
            if (!std.mem.startsWith(u8, raw, "`${")) break :blk null;
            if (!std.mem.endsWith(u8, raw, "}`")) break :blk null;

            const inner = js_unwrap_expression(sub_first.child_first() orelse break :blk null);

            break :blk switch (inner.kind()) {
                .string_node => safety.unquoted(inner.text(context.source)),
                .template_string => if (inner.child_first_of(.template_substitution) == null)
                    safety.unquoted(inner.text(context.source))
                else
                    null,
                else => null,
            };
        },
        else => null,
    };
}

fn js_is_static_string(node: JsView) bool {
    assert(node.index() < node.node_count());

    const static = switch (node.kind()) {
        .string_node => true,
        .template_string => node.child_first_of(.template_substitution) == null,
        else => false,
    };

    if (node.kind() == .string_node) assert(static);

    return static;
}

fn js_is_evaluated_string(root: JsView) bool {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..root.node_count()) |_| {
        if (current.kind() == .string_node) return true;
        if (current.kind() == .template_string) return true;

        current = js_operand_inside(current) orelse js_operand_after(&.{
            .node = current,
            .root = root,
        }) orelse break;

        assert(current.index() > root.index());
    }

    return false;
}

fn js_operand_inside(node: JsView) ?JsView {
    assert(node.index() < node.node_count());

    const operand = switch (node.kind()) {
        .as_expression,
        .instantiation_expression,
        .non_null_expression,
        .parenthesized_expression,
        .satisfies_expression,
        => node.child_first(),
        .binary_expression => if (node.holds(.plus)) node.child_first() else null,
        .type_assertion => node.child_at(1),
        else => null,
    };

    if (operand) |held| assert(held.index() > node.index());

    return operand;
}

fn js_operand_after(options: *const struct { node: JsView, root: JsView }) ?JsView {
    assert(options.root.index() <= options.node.index());
    assert(options.node.index() < options.node.node_count());

    var current = options.node;

    for (0..options.node.node_count()) |_| {
        if (current.index() == options.root.index()) return null;

        const parent = current.parent() orelse return null;

        if (parent.kind() == .binary_expression) {
            if (current.sibling_next()) |sibling| return sibling;
        }

        current = parent;
    }

    return null;
}

fn python_run(context: *const Context, semantic: *const PythonSemantic, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const node = calls.next() orelse break;
        const anchor = python_call_anchor(context, semantic, node.python) orelse continue;

        assert(anchor.end() <= context.source.len);

        sink.report(anchor, message);
    }

    python_report_value_references(context, semantic, sink);
}

fn python_call_anchor(
    context: *const Context,
    semantic: *const PythonSemantic,
    call_node: PythonView,
) ?Span {
    assert(call_node.kind() == .call);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return null;
    const callee = py_unwrap_parens(call.callee() orelse return null);

    if (callee.kind() == .attribute) {
        if (callee.token_first(.identifier)) |token| {
            if (scan.word_in(&python_execution_methods, context.front_text(token))) {
                return py_expression_head_span(callee);
            }
        }
    }

    const resolved = py_resolve_expression(context, semantic, callee, call_node.span().offset);
    if (resolved.kind != .path) return null;

    const path = resolved.slice() orelse return null;
    if (!is_watched_path(context, path)) return null;

    if (py_timeit_call_is_callable_only(
        context,
        semantic,
        &.{ .call_node = call_node, .callee = callee },
        path,
    )) return null;

    return py_expression_head_span(callee);
}

fn py_timeit_call_is_callable_only(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct { call_node: PythonView, callee: PythonView },
    path: []const u8,
) bool {
    assert(options.call_node.kind() == .call);
    assert(path.len > 0);

    if (scan.word_in(&python_timeit_direct_paths, path)) {
        return py_timeit_arguments_are_callable(context, semantic, options.call_node);
    }

    if (!scan.word_in(&python_timeit_timer_paths, path)) return false;
    if (options.callee.kind() != .attribute) return false;

    const timer_call = py_resolve_timer_call(
        context,
        semantic,
        options.callee.child_first() orelse return false,
    ) orelse return false;

    return py_timeit_arguments_are_callable(context, semantic, timer_call);
}

fn py_resolve_timer_call(
    context: *const Context,
    semantic: *const PythonSemantic,
    root: PythonView,
) ?PythonView {
    assert(context.front.language == .python);
    assert(root.index() < root.node_count());

    var current = root;

    for (0..py_alias_depth_max) |_| {
        current = py_unwrap_parens(current);
        if (current.kind() == .call) return current;
        if (current.kind() != .name_node) return null;

        const reference = semantic.reference_bound_named(current.span()) orelse return null;
        const bound = semantic.reference_at(reference).resolution.bound;

        current = py_binding_rhs(context, semantic.at(bound)) orelse return null;
    }

    return null;
}

fn py_timeit_arguments_are_callable(
    context: *const Context,
    semantic: *const PythonSemantic,
    call_node: PythonView,
) bool {
    assert(call_node.kind() == .call);
    assert(context.front.language == .python);

    const call = call_node.as_call() orelse return false;
    var arguments = call.arguments();
    const position_statement = arguments.next();
    const position_setup = arguments.next();
    const stmt = position_statement orelse py_call_keyword(context, call, "stmt");
    const setup = position_setup orelse py_call_keyword(context, call, "setup");
    if (stmt == null) return false;
    if (!py_expression_is_known_callable(context, semantic, stmt.?)) return false;

    if (setup) |held| {
        if (!py_expression_is_known_callable(context, semantic, held)) return false;
    }

    return true;
}

fn py_call_keyword(
    context: *const Context,
    call: scylla.python.Call,
    wanted: []const u8,
) ?PythonView {
    assert(wanted.len > 0);
    assert(call.view.kind() == .call);

    var keywords = call.keywords();

    for (0..keywords.remaining) |_| {
        const keyword = keywords.next() orelse break;
        const position = keyword.name_token() orelse continue;
        if (std.mem.eql(u8, keyword.view.token_at(position).text(context.source), wanted)) {
            return keyword.value();
        }
    }

    return null;
}

fn py_expression_is_known_callable(
    context: *const Context,
    semantic: *const PythonSemantic,
    root: PythonView,
) bool {
    assert(context.front.language == .python);
    assert(root.index() < root.node_count());

    var current = root;

    for (0..py_alias_depth_max) |_| {
        current = py_unwrap_parens(current);
        if (current.kind() == .lambda) return true;
        if (current.kind() != .name_node) return false;

        const reference = semantic.reference_bound_named(current.span()) orelse return false;
        const bound = semantic.reference_at(reference).resolution.bound;
        const binding = semantic.at(bound);
        if (binding.node >= context.front.node_count()) return false;

        const declaration = context.view(binding.node).python;

        switch (declaration.kind()) {
            .async_function_def, .class_def, .function_def => return true,
            else => {},
        }

        current = py_binding_rhs(context, binding) orelse return false;
    }

    return false;
}

fn python_report_value_references(
    context: *const Context,
    semantic: *const PythonSemantic,
    sink: *Sink,
) void {
    assert(context.front.language == .python);
    assert(semantic.reference_count() <= std.math.maxInt(u32));

    for (0..semantic.reference_count()) |position| {
        const reference = semantic.reference_at(@intCast(position));
        if (reference.context != .load) continue;
        if (reference.node >= context.front.node_count()) continue;

        const node = context.view(reference.node).python;
        if (node.kind() != .name_node) continue;
        if (py_reference_is_safe_or_callee(node)) continue;

        const report = switch (reference.resolution) {
            .bound => blk: {
                const resolved = py_resolve_expression(
                    context,
                    semantic,
                    node,
                    reference.name.offset,
                );

                if (resolved.kind != .path) break :blk false;

                const path = resolved.slice() orelse break :blk false;

                break :blk py_path_is_watched_builtin(context, path);
            },
            .builtin, .external, .maybe, .unresolved => scan.word_listed(
                context.conventions.dynamic_execution_names,
                context.span_text(reference.name),
            ),
        };

        if (!report) continue;

        assert(reference.name.end() <= context.source.len);

        sink.report(reference.name, message);
    }

    for (context.front.nodes_of(.expression)) |node_index| {
        const node = context.view(node_index).python;

        if (node.kind() != .attribute) {
            if (node.kind() != .subscript) continue;
        }

        if (py_reference_is_safe_or_callee(node)) continue;

        const resolved = py_resolve_expression(context, semantic, node, node.span().offset);
        if (resolved.kind != .path) continue;

        const path = resolved.slice() orelse continue;
        if (!py_path_is_watched_builtin(context, path)) continue;

        const anchor = py_expression_head_span(node);

        assert(anchor.end() <= context.source.len);

        sink.report(anchor, message);
    }
}

fn py_path_is_watched_builtin(context: *const Context, path: []const u8) bool {
    assert(context.front.language == .python);
    assert(path.len > 0);

    const prefix = python_builtins_module ++ ".";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return scan.word_listed(context.conventions.dynamic_execution_names, path[prefix.len..]);
}

fn py_reference_is_safe_or_callee(target: PythonView) bool {
    assert(target.kind() == .name_node or
        target.kind() == .attribute or
        target.kind() == .subscript);
    assert(target.index() < target.node_count());

    var current = target;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return false;

        if (parent.kind() == .parenthesized) {
            current = parent;

            continue;
        }

        if (parent.kind() == .call) {
            const call = parent.as_call() orelse return false;
            const callee = call.callee() orelse return false;
            return callee.index() == current.index();
        }

        if (parent.kind() == .attribute) {
            const receiver = parent.child_first() orelse return false;
            return receiver.index() == current.index();
        }

        return parent.kind() == .compare;
    }

    return false;
}

fn py_unwrap_parens(root: PythonView) PythonView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..paren_peel_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= root.index());

    return current;
}

fn py_expression_head_span(root: PythonView) Span {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..paren_peel_max) |_| {
        current = py_unwrap_parens(current);

        switch (current.kind()) {
            .attribute, .call, .subscript => {
                current = current.child_first() orelse break;
            },
            else => break,
        }
    }

    if (current.kind() == .name_node) return current.span();
    return current.token_at(current.token_start()).span();
}

fn py_static_string(context: *const Context, node_in: PythonView) ?[]const u8 {
    assert(node_in.index() < node_in.node_count());
    assert(node_in.span().end() <= context.source.len);

    const node = py_unwrap_parens(node_in);
    if (node.kind() != .constant) return null;

    const constant = node.as_constant() orelse return null;
    if (constant.literal_class() != .text) return null;

    var pieces = constant.pieces();
    _ = pieces.next() orelse return null;
    if (pieces.next() != null) return null;

    const span = constant.content_span(context.source);
    if (span.length == 0) return null;
    return context.span_text(span);
}

fn py_resolve_expression(
    context: *const Context,
    semantic: *const PythonSemantic,
    root: PythonView,
    site_offset: u32,
) PyResolved {
    assert(context.front.language == .python);
    assert(root.index() < root.node_count());
    assert(site_offset <= context.source.len);

    var steps: [py_resolve_depth_max]PyStep = undefined;
    var step_count: u32 = 0;
    var aliases_followed: u32 = 0;
    var current = root;
    var resolved: PyResolved = .{};
    var is_builtins_dunder = false;

    for (0..py_resolve_depth_max * 2) |_| {
        current = py_unwrap_parens(current);

        if (current.kind() == .name_node) {
            const outcome = py_step_name(context, semantic, &.{
                .aliases_followed = &aliases_followed,
                .builder = &resolved.builder,
                .is_builtins_dunder = &is_builtins_dunder,
                .name_node = current,
                .site_offset = site_offset,
            });

            switch (outcome) {
                .done => break,
                .follow => |rhs| {
                    current = rhs;

                    continue;
                },
                .none => return .{},
            }
        }

        if (step_count >= py_resolve_depth_max) return .{};

        current = py_step_postfix(context, semantic, current, &steps[step_count]) orelse return .{};
        step_count += 1;
    } else return .{};

    return py_replay_steps(&resolved.builder, steps[0..step_count], is_builtins_dunder);
}

fn py_step_postfix(
    context: *const Context,
    semantic: *const PythonSemantic,
    node: PythonView,
    step_out: *PyStep,
) ?PythonView {
    assert(node.index() < node.node_count());
    assert(context.front.language == .python);

    switch (node.kind()) {
        .attribute => {
            const token = node.token_first(.identifier) orelse return null;
            const attribute = context.front_text(token);

            step_out.* = if (std.mem.eql(u8, attribute, python_dictionary_attribute))
                .to_dictionary
            else
                .{ .attribute = attribute };

            return node.child_first();
        },
        .subscript => {
            const key_node = node.child_at(1) orelse return null;
            const key = py_static_string(context, key_node) orelse return null;

            step_out.* = .{ .dictionary_lookup = key };

            return node.child_first();
        },
        .call => return py_step_call(context, semantic, node, step_out),
        else => return null,
    }
}

fn py_step_call(
    context: *const Context,
    semantic: *const PythonSemantic,
    call_node: PythonView,
    step_out: *PyStep,
) ?PythonView {
    assert(call_node.kind() == .call);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return null;
    const callee = py_unwrap_parens(call.callee() orelse return null);

    if (py_callee_is_builtin(context, semantic, callee, python_getattr_name)) {
        var arguments = call.arguments();
        const object = arguments.next() orelse return null;
        const name_argument = arguments.next() orelse return null;
        const attribute = py_static_string(context, name_argument) orelse return null;

        step_out.* = .{ .attribute = attribute };

        return object;
    }

    if (py_callee_is_builtin(context, semantic, callee, python_namespace_function)) {
        var arguments = call.arguments();
        const object = arguments.next() orelse return null;
        if (arguments.next() != null) return null;

        step_out.* = .to_dictionary;

        return object;
    }

    step_out.* = .call_instance;

    return callee;
}

fn py_callee_is_builtin(
    context: *const Context,
    semantic: *const PythonSemantic,
    callee: PythonView,
    wanted: []const u8,
) bool {
    assert(callee.index() < callee.node_count());
    assert(wanted.len > 0);

    if (callee.kind() == .name_node) {
        if (!std.mem.eql(u8, callee.text(context.source), wanted)) return false;
        return semantic.reference_bound_named(callee.span()) == null;
    }

    if (callee.kind() != .attribute) return false;

    const attribute_token = callee.token_first(.identifier) orelse return false;
    if (!std.mem.eql(u8, context.front_text(attribute_token), wanted)) return false;

    const owner = py_unwrap_parens(callee.child_first() orelse return false);
    if (owner.kind() != .name_node) return false;

    const owner_text = owner.text(context.source);
    if (std.mem.eql(u8, owner_text, python_builtins_dunder)) {
        return semantic.reference_bound_named(owner.span()) == null;
    }

    if (semantic.reference_bound_named(owner.span())) |reference| {
        const bound = semantic.reference_at(reference).resolution.bound;
        const binding = semantic.at(bound);
        if (!binding.kind.imports()) return false;

        var builder: PathBuilder = .{};
        if (!append_import_prefix(context, &builder, binding)) return false;

        const path = builder.slice() orelse return false;
        return std.mem.eql(u8, path, python_builtins_module);
    }

    return std.mem.eql(u8, owner_text, python_builtins_module);
}

fn py_step_name(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct {
        aliases_followed: *u32,
        builder: *PathBuilder,
        is_builtins_dunder: *bool,
        name_node: PythonView,
        site_offset: u32,
    },
) PyNameStep {
    assert(options.name_node.kind() == .name_node);
    assert(options.name_node.span().end() <= context.source.len);

    const name = options.name_node.text(context.source);

    if (semantic.reference_bound_named(options.name_node.span())) |reference| {
        const bound = semantic.reference_at(reference).resolution.bound;

        return py_step_bound(context, semantic, &.{
            .aliases_followed = options.aliases_followed,
            .bound_start = bound,
            .builder = options.builder,
            .name = name,
            .site_offset = options.site_offset,
        });
    }

    if (std.mem.eql(u8, name, python_builtins_dunder)) {
        options.builder.append_segment(python_builtins_module);
        options.is_builtins_dunder.* = true;

        return .done;
    }

    if (scan.word_listed(context.conventions.dynamic_execution_names, name)) {
        options.builder.append_segment(python_builtins_module);
        options.builder.append_segment(name);

        return .done;
    }

    options.builder.append_segment(name);

    return .done;
}

fn py_step_bound(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct {
        aliases_followed: *u32,
        bound_start: u32,
        builder: *PathBuilder,
        name: []const u8,
        site_offset: u32,
    },
) PyNameStep {
    assert(options.bound_start < semantic.count());
    assert(options.name.len > 0);

    var current = options.bound_start;

    for (0..semantic.count() + 1) |_| {
        const binding = semantic.at(current);

        const fallback = py_except_fallback(context, .{
            .binding_node = binding.node,
            .site_offset = options.site_offset,
        });

        if (binding.kind.imports()) {
            switch (py_step_import_binding(context, options.builder, binding, fallback)) {
                .done => return .done,
                .none => return .none,
                .skip => {},
            }
        }

        if (!fallback) {
            if (py_binding_rhs(context, binding)) |rhs| {
                if (options.aliases_followed.* >= py_alias_depth_max) return .none;

                options.aliases_followed.* += 1;

                return .{ .follow = rhs };
            }

            return .none;
        }

        const previous = binding.name_previous;

        if (previous >= semantic.count()) {
            if (!scan.word_listed(context.conventions.dynamic_execution_names, options.name)) {
                return .none;
            }

            options.builder.append_segment(python_builtins_module);
            options.builder.append_segment(options.name);

            return .done;
        }

        assert(previous < current);

        current = previous;
    }

    return .none;
}

fn py_step_import_binding(
    context: *const Context,
    builder: *PathBuilder,
    binding: PythonSemantic.Binding,
    fallback: bool,
) enum { done, none, skip } {
    assert(context.front.language == .python);
    assert(binding.kind.imports());

    var candidate: PathBuilder = .{};

    if (!append_import_prefix(context, &candidate, binding)) {
        return if (fallback) .skip else .none;
    }

    const relevant = if (candidate.slice()) |prefix|
        is_watched_path(context, prefix) or watches_the_module(context, prefix)
    else
        false;

    const counted = !fallback or relevant;

    if (counted) {
        builder.* = candidate;

        return .done;
    }

    return .skip;
}

fn py_except_fallback(
    context: *const Context,
    options: struct { binding_node: u32, site_offset: u32 },
) bool {
    assert(context.front.language == .python);
    assert(options.site_offset <= context.source.len);

    if (options.binding_node >= context.front.node_count()) return false;

    const handler = enclosing_except_handler(context, options.binding_node) orelse return false;
    return !handler.span().contains(options.site_offset);
}

fn py_binding_rhs(context: *const Context, binding: PythonSemantic.Binding) ?PythonView {
    assert(context.front.language == .python);
    assert(binding.node <= context.front.node_count());

    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).python;

    if (node.kind() == .arg) {
        const argument = node.as_argument() orelse return null;
        return argument.default();
    }

    const parent = node.parent() orelse return null;

    switch (parent.kind()) {
        .ann_assign, .assign => {
            const assign = parent.as_assign() orelse return null;
            const value = assign.value() orelse return null;
            if (value.index() == node.index()) return null;

            var targets = assign.targets();
            const first = py_unwrap_parens(targets.next() orelse return null);
            if (first.index() != node.index()) return null;
            return value;
        },
        .named_expr => {
            const target = parent.child_at(0) orelse return null;
            if (target.index() != node.index()) return null;
            return parent.child_at(1);
        },
        else => return null,
    }
}

fn py_replay_steps(
    builder: *PathBuilder,
    steps: []const PyStep,
    is_builtins_dunder: bool,
) PyResolved {
    assert(steps.len <= py_resolve_depth_max);
    assert(builder.length <= path_bytes_max);

    var result: PyResolved = .{ .builder = builder.*, .kind = .path };
    var is_dictionary = false;
    var dunder = is_builtins_dunder;
    var index = steps.len;

    for (0..steps.len) |_| {
        index -= 1;

        switch (steps[index]) {
            .attribute => |segment| {
                if (is_dictionary) return .{};

                dunder = false;
                result.builder.append_segment(segment);
                result.kind = .path;
            },
            .to_dictionary => {
                is_dictionary = true;
                dunder = false;
                result.kind = .namespace_dictionary;
            },
            .dictionary_lookup => |key| {
                if (!is_dictionary) {
                    if (!dunder) return .{};
                }

                is_dictionary = false;
                dunder = false;
                result.builder.append_segment(key);
                result.kind = .path;
            },
            .call_instance => {
                if (is_dictionary) return .{};

                dunder = false;
                result.kind = .instance;
            },
        }
    }

    return result;
}

fn declares_its_name(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const before = context.tokens[index - 1];

    assert(before.offset <= context.tokens[index].offset);

    if (before.is_keyword(.function)) return true;
    return before.is_keyword(.@"struct");
}

fn dynamic_head(context: *const Context, imports: ?*const Imports, index: u32) ?Span {
    assert(index < context.tokens.len);

    if (context.front.language == .python) return python_dynamic_head(context, imports, index);

    const tokens = context.tokens;
    const token = tokens[index];
    const conventions = context.conventions;

    const dotted = dotted: {
        if (index == 0) break :dotted false;

        break :dotted tokens[index - 1].is_punctuation(.dot);
    };

    if (!dotted) {
        const text = context.text(token);

        if (scan.word_listed(conventions.dynamic_execution_names, text)) return token.span();
        if (!scan.word_listed(conventions.dynamic_execution_string_names, text)) return null;
        if (index + 2 >= tokens.len) return null;
        if (tokens[index + 2].kind != .string) return null;
        return token.span();
    }

    if (index < 2) return null;

    const module = tokens[index - 2];
    if (module.kind != .identifier) return null;

    if (index >= 3) {
        if (tokens[index - 3].is_punctuation(.dot)) return null;
    }

    const path = context.source[module.offset..token.end()];

    assert(path.len >= token.length);

    if (scan.word_listed(conventions.dynamic_execution_paths, path)) return module.span();
    return null;
}

fn python_dynamic_head(context: *const Context, imports: ?*const Imports, index: u32) ?Span {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    var head = index;

    for (0..dotted_segment_count_max) |_| {
        if (head < 2) break;
        if (!tokens[head - 1].is_punctuation(.dot)) break;
        if (tokens[head - 2].kind != .identifier) break;

        head -= 2;
    }

    const chained = head > 0 and tokens[head - 1].is_punctuation(.dot);

    if (chained) {
        if (scan.word_in(&python_execution_methods, context.text(tokens[index]))) {
            return tokens[index].span();
        }

        return null;
    }

    if (head < index) {
        if (scan.word_in(&python_execution_methods, context.text(tokens[index]))) {
            return tokens[head].span();
        }
    }

    return python_fallback_head(context, imports, .{ .head = head, .index = index });
}

fn enclosing_except_handler(context: *const Context, node_index: u32) ?PythonView {
    assert(context.front.language == .python);
    assert(node_index < context.front.node_count());

    var current = context.view(node_index).python.parent();

    for (0..context.front.node_count()) |_| {
        const held = current orelse return null;

        switch (held.kind()) {
            .except_handler => return held,
            .async_function_def, .class_def, .function_def, .lambda, .module => return null,
            else => {},
        }

        current = held.parent();
    }

    return null;
}

fn python_fallback_head(
    context: *const Context,
    imports: ?*const Imports,
    options: CallHead,
) ?Span {
    assert(options.head <= options.index);
    assert(options.index < context.tokens.len);

    const head_token = context.tokens[options.head];
    const head_name = context.text(head_token);

    if (options.head == options.index) {
        if (scan.word_listed(context.conventions.dynamic_execution_names, head_name)) {
            return head_token.span();
        }

        if (imports) |held| {
            if (held.binds_a_member(head_name)) return head_token.span();
        }

        return null;
    }

    var builder: PathBuilder = .{};

    builder.append_segment(head_name);
    append_dotted_suffix(context, &builder, options);

    if (builder.slice()) |path| {
        if (is_watched_path(context, path)) return head_token.span();
    }

    const held = imports orelse return null;
    const target = held.module_of(head_name) orelse return null;
    var aliased: PathBuilder = .{};

    aliased.append_segment(target);
    append_dotted_suffix(context, &aliased, options);

    const resolved = aliased.slice() orelse return null;
    if (is_watched_path(context, resolved)) return head_token.span();
    return null;
}

fn append_import_prefix(
    context: *const Context,
    builder: *PathBuilder,
    binding: PythonSemantic.Binding,
) bool {
    assert(binding.kind.imports());
    assert(binding.node < context.front.node_count());

    const alias = context.view(binding.node).python.as_alias() orelse return false;

    switch (binding.kind) {
        .import, .submodule_import => {
            const asname = alias.asname_token();
            var identifiers = alias.view.positions_of(.identifier);

            for (0..alias.view.raw.len + 1) |_| {
                const position = identifiers.next() orelse break;

                if (asname) |held| {
                    if (position >= held) break;
                }

                builder.append_segment(context.front_text(position));

                if (asname == null) break;
            }

            return builder.length > 0;
        },
        .import_from => {
            const parent = alias.view.parent() orelse return false;
            const imported = parent.as_import() orelse return false;
            if (imported.level() > 0) return false;

            append_module_segments(context, builder, imported);

            const member = alias.view.token_first(.identifier) orelse return false;

            builder.append_segment(context.front_text(member));

            return true;
        },
        else => return false,
    }
}

fn append_module_segments(
    context: *const Context,
    builder: *PathBuilder,
    imported: PythonImport,
) void {
    assert(imported.view.kind() == .import_from);
    assert(imported.level() == 0);

    var positions = imported.view.positions();
    var started = false;

    for (0..imported.view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = imported.view.token_kind(position);
        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;

        builder.append_segment(context.front_text(position));
    }
}

fn append_dotted_suffix(
    context: *const Context,
    builder: *PathBuilder,
    options: CallHead,
) void {
    assert(options.head <= options.index);
    assert(options.index < context.tokens.len);

    var cursor = options.head;

    for (0..dotted_segment_count_max) |_| {
        if (cursor >= options.index) break;

        cursor += 2;

        assert(cursor <= options.index);

        builder.append_segment(context.text(context.tokens[cursor]));
    }
}

fn is_watched_path(context: *const Context, path: []const u8) bool {
    assert(path.len > 0);
    assert(context.front.language == .python);

    if (scan.word_listed(context.conventions.dynamic_execution_paths, path)) return true;
    return scan.word_in(&extra_python_paths, path);
}

fn import_keyword_after(context: *const Context, from: u32) ?u32 {
    assert(from < context.tokens.len);

    const end = stream.statement_end(context.tokens, from + 1);

    assert(end > from);

    const keyword: u32 = for (context.tokens[from + 1 .. end], from + 1..) |token, position| {
        if (!token.is_keyword(.import)) continue;
        if (position == from + 1) return null;
        if (std.mem.eql(u8, context.text(token), import_word)) break @intCast(position);
    } else return null;

    assert(keyword > from + 1);
    assert(keyword < end);

    return keyword;
}

fn opens_an_import_entry(context: *const Context, index: u32) bool {
    assert(index > 0);
    assert(index < context.tokens.len);

    const before = context.tokens[index - 1];
    if (before.is_keyword(.import)) return true;
    if (before.is_punctuation(.comma)) return true;
    return before.is_punctuation(.paren_open);
}

fn dotted_path_end(context: *const Context, options: struct { end: u32, start: u32 }) u32 {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;
    var last = options.start;

    for (options.start..options.end) |_| {
        if (last + 2 >= options.end) break;
        if (!tokens[last + 1].is_punctuation(.dot)) break;
        if (tokens[last + 2].kind != .identifier) break;

        last += 2;
    }

    assert(last < options.end);

    return last;
}

fn alias_after(context: *const Context, options: struct { end: u32, last: u32 }) ?[]const u8 {
    assert(options.last < options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;
    if (options.last + 2 >= options.end) return null;
    if (!std.mem.eql(u8, context.text(tokens[options.last + 1]), alias_word)) return null;
    if (tokens[options.last + 2].kind != .identifier) return null;
    return context.text(tokens[options.last + 2]);
}

fn watches_the_module(context: *const Context, module: []const u8) bool {
    assert(module.len > 0);
    assert(context.conventions.dynamic_execution_paths.len <= std.math.maxInt(u32));

    for (context.conventions.dynamic_execution_paths) |path| {
        if (path_has_module(&.{ .module = module, .path = path })) return true;
    }

    if (context.front.language != .python) return false;

    for (extra_python_paths) |path| {
        if (path_has_module(&.{ .module = module, .path = path })) return true;
    }

    return false;
}

fn path_has_module(options: *const struct { module: []const u8, path: []const u8 }) bool {
    assert(options.path.len > 0);
    assert(options.module.len > 0);

    if (options.path.len <= options.module.len + 1) return false;
    if (!std.mem.startsWith(u8, options.path, options.module)) return false;
    return options.path[options.module.len] == '.';
}

fn watched(
    context: *const Context,
    options: *const struct { member: []const u8, module: []const u8 },
) bool {
    assert(options.member.len > 0);
    assert(options.module.len > 0);

    for (context.conventions.dynamic_execution_paths) |path| {
        if (path_matches_member(&.{
            .member = options.member,
            .module = options.module,
            .path = path,
        })) {
            return true;
        }
    }

    if (context.front.language != .python) return false;

    for (extra_python_paths) |path| {
        if (path_matches_member(&.{
            .member = options.member,
            .module = options.module,
            .path = path,
        })) {
            return true;
        }
    }

    return false;
}

fn path_matches_member(
    options: *const struct { member: []const u8, module: []const u8, path: []const u8 },
) bool {
    assert(options.module.len > 0);
    assert(options.member.len > 0);

    if (options.path.len != options.module.len + 1 + options.member.len) return false;
    if (!std.mem.startsWith(u8, options.path, options.module)) return false;
    if (options.path[options.module.len] != '.') return false;
    return std.mem.endsWith(u8, options.path, options.member);
}

fn dynamic_comma_head(context: *const Context, index: u32) ?Span {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const token = tokens[index];

    if (!scan.word_listed(context.conventions.dynamic_execution_names, context.text(token))) {
        return null;
    }

    if (index == 0) return null;
    if (index + 2 >= tokens.len) return null;
    if (!tokens[index - 1].is_punctuation(.comma)) return null;
    if (!tokens[index + 1].is_punctuation(.paren_close)) return null;
    if (!tokens[index + 2].is_punctuation(.paren_open)) return null;

    assert(token.kind == .identifier);

    return token.span();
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

test "a dotted compile is not dynamic execution" {
    try testing.expect_quiet(@This(), .python, "import re\n\nPATTERN = re.compile(r\"a\")\n");
}

test "a builtins qualified exec is dynamic execution" {
    try expect_count(.python, "import builtins\n\n\ndef f(text):\n    builtins.exec(text)\n", 1);
}

test "a dunder import is dynamic execution" {
    try expect_count(.python, "def f(name):\n    __import__(name)\n", 1);
}

test "a host qualified eval is dynamic execution" {
    const source = "globalThis.eval(text);\nwindow.eval(text);\n(0, eval)(text);\nvm." ++
        "runInThisContext(text);\nconst script = new vm.Script(text);\n";

    try expect_count(.javascript, source, 5);
}

test "a timer given a string is dynamic execution" {
    const source = "setTimeout(\"run()\", 0);\nsetInterval(`run()`, 0);\nsetTimeout(() => " ++
        "run(), 0);\nsetTimeout(run, 0);\n";

    try expect_count(.typescript, source, 2);
}

test "an import module is dynamic execution" {
    const source = "import importlib\n\nimportlib.import_module(name)\n" ++
        "importlib.__import__(name)\njson.loads(data)\n";

    try expect_count(.python, source, 2);
}

test "a pickle load restores data rather than running code" {
    const source = "import pickle\n\n\ndef test_dumps(zs):\n    assert_equal(zs, " ++
        "pickle.loads(zs.dumps()))\n    with open(path, \"rb\") as handle:\n" ++
        "        return pickle.load(handle)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "an eval of a repr or of a v8 intrinsic is still dynamic execution" {
    const python = "def test_view(xx):\n    assert_array_equal(eval(repr(xx), " ++
        "dict(array=np.array)), xx)\n";

    const typescript = "const hasFast: (o: object) => boolean = eval(\"(o) => " ++
        "%HasFastProperties(o)\");\n";

    try expect_count(.python, python, 1);
    try expect_count(.typescript, typescript, 1);
}

test "a dynamic call inside a test is still reported" {
    try expect_count(.python, "def test_run():\n    exec(text)\n", 1);
}

test "a method named like a dynamic call is a definition" {
    const source = "class Literal:\n    def eval(self, context):\n        return self.value\n\n" ++
        "    def compile(self, side):\n        return exec(side)\n";

    try expect_count(.python, source, 1);
}

test "a dynamic call is reported" {
    try expect_count(.python, "def f(text):\n    return eval(text)\n", 1);
}

test "a watched member brought in by an import is dynamic execution" {
    const source = "from importlib import import_module\nfrom builtins import (\n" ++
        "    eval as ev,\n    compile,\n)\nimport importlib as il\nimport builtins as b\n" ++
        "\n\ndef f(name, s):\n    import_module(name)\n    ev(s)\n" ++
        "    il.import_module(name)\n    b.exec(s)\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 14, 5 },
    });
}

test "an unwatched member brought in by an import is quiet" {
    const source = "from os import path\nfrom loader import import_module\nimport json as ev\n" ++
        "from importlib import import_module as load\n\n\ndef f(name):\n" ++
        "    path(name)\n    import_module(name)\n    ev.loads(name)\n" ++
        "    return load\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a dynamic call inside a format string field is reported" {
    const source = "print(f\"{eval(s)}\")\nprint(t\"{exec(s)}\")\n" ++
        "print(f\"{value!r:>{width}} eval(s)\")\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 1, 10 }, .{ 2, 10 } });
}

test "a dynamic call inside a template substitution is reported" {
    const source = "print(`${eval(s)}`);\nprint(`a${`b${eval(s)}`}c eval(s)`);\n" ++
        "print(`${{ key: eval(s) }.key}`);\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 1, 10 },
        .{ 2, 15 },
        .{ 3, 17 },
    });
}

test "a python builtin shadowed by an import, function, or class is quiet" {
    const imported = "from re import compile\nfrom ast import literal_eval as eval\n\n" ++
        "PATTERN = compile(\"a\")\nVALUE = eval(text)\n";

    const declared = "def compile(text):\n    return text\n\n\nclass compile_box(object):\n" ++
        "    pass\n\n\nclass exec(object):\n    pass\n\n\ndef f(text):\n" ++
        "    return compile(text), exec()\n";

    const header = "class compile(object):\n    pass\n";

    try testing.expect_quiet(@This(), .python, imported);
    try testing.expect_quiet(@This(), .python, declared);
    try testing.expect_quiet(@This(), .python, header);
}

test "a python runtime loader or exec_module call is dynamic execution" {
    const source = "import importlib\nimport pkgutil\nimport runpy\n" ++
        "from django.utils.module_loading import import_string\n" ++
        "from django.utils import module_loading\n\n\ndef f(path, mod, spec):\n" ++
        "    runpy.run_path(path)\n    runpy.run_module(path)\n    importlib.reload(mod)\n" ++
        "    pkgutil.resolve_name(path)\n    spec.loader.exec_module(mod)\n" ++
        "    import_string(path)\n    module_loading.import_string(path)\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 14, 5 },
        .{ 15, 5 },
    });
}

test "a python pkgutil.resolve_name import and alias are dynamic execution" {
    const imported = "from pkgutil import resolve_name\n" ++
        "from pkgutil import resolve_name as load_name\n" ++
        "import pkgutil as pu\n\n\ndef f(name):\n" ++
        "    resolve_name(name)\n    load_name(name)\n    pu.resolve_name(name)\n";

    const fallback = "try:\n    from pkgutil import resolve_name\n" ++
        "except ImportError:\n    resolve_name = None\n\nresolve_name(name)\n";

    const shadowed = "from other import resolve_name\n\n\ndef f(name):\n" ++
        "    return resolve_name(name)\n";

    const declared = "def resolve_name(name):\n    return name\n\n\ndef f(name):\n" ++
        "    return resolve_name(name)\n";

    const rebound = "from pkgutil import resolve_name\nresolve_name = safe_fn\n\n" ++
        "resolve_name(name)\n";

    try testing.expect_anchors(@This(), .python, imported, &.{
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
    });

    try testing.expect_anchors(@This(), .python, fallback, &.{.{ 6, 1 }});
    try testing.expect_quiet(@This(), .python, shadowed);
    try testing.expect_quiet(@This(), .python, declared);
    try testing.expect_quiet(@This(), .python, rebound);
}

test "a python aliased import on the line of a header is followed" {
    const source = "if True: import importlib as il\nil.import_module(\"a\")\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 2, 1 }});
}

test "a watched python import rebound only inside an except fallback still reports" {
    const import_string_fallback = "try:\n" ++
        "    from django.utils.module_loading import import_string\n" ++
        "except ImportError:\n    import_string = None\n\nimport_string(path)\n";

    const def_fallback = "try:\n    from importlib import import_module\n" ++
        "except ImportError:\n    def import_module(name):\n        return load(name)\n\n" ++
        "import_module(name)\n";

    const module_alias_fallback = "try:\n    import importlib as il\nexcept ImportError:\n" ++
        "    il = None\n\ndef run(name):\n    return il.import_module(name)\n";

    const unconditional = "from importlib import import_module\nimport_module = safe_fn\n\n" ++
        "import_module(name)\n";

    const inside_except = "try:\n    from importlib import import_module\n" ++
        "except ImportError:\n    import_module = safe_fn\n    import_module(name)\n";

    try testing.expect_anchors(@This(), .python, import_string_fallback, &.{.{ 6, 1 }});
    try testing.expect_anchors(@This(), .python, def_fallback, &.{.{ 7, 1 }});
    try testing.expect_anchors(@This(), .python, module_alias_fallback, &.{.{ 7, 12 }});
    try testing.expect_quiet(@This(), .python, unconditional);
    try testing.expect_quiet(@This(), .python, inside_except);
}

test "javascript method and interface declarations named eval or Function are quiet" {
    const source_javascript =
        \\class A {
        \\    eval(code) { return code; }
        \\    get eval() { return 1; }
        \\    static Function() { return 1; }
        \\    async eval(code) { return code; }
        \\    *eval(code) { yield code; }
        \\}
        \\const o = { eval(x) { return x; } };
        \\
    ;

    const source_typescript =
        \\interface X {
        \\    eval(code: string): void;
        \\    Function(code: string): void;
        \\}
        \\abstract class Base {
        \\    abstract eval(code: string): void;
        \\}
        \\declare function eval(code: string): unknown;
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, source_javascript);
    try testing.expect_quiet(@This(), .typescript, source_typescript);
}

test "javascript optional chain and parenthesized eval calls are reported" {
    const source =
        \\eval?.(s);
        \\window.eval?.(s);
        \\window?.eval?.(s);
        \\(eval)(s);
        \\((0, eval))(s);
        \\new (window.Function)(s);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 2 },
        .{ 5, 6 },
        .{ 6, 6 },
    });
}

test "javascript global, indirect, bracket, host timers, vm imports and dynamic loaders" {
    const spellings =
        \\global.eval(s);
        \\eval.call(null, s);
        \\Function.apply(null, parts);
        \\global["eval"](s);
        \\window.setTimeout("run()", 0);
        \\globalThis.setInterval(`run()`, 0);
        \\setTimeout.call(null, "run()", 0);
        \\require("vm").runInThisContext(code);
        \\import(name);
        \\require(name);
        \\import(`./mod/${name}`);
        \\
    ;

    const imports =
        \\import { runInThisContext, runInNewContext as runNew } from "node:vm";
        \\import * as nodeVm from "vm";
        \\const { compileFunction } = require("node:vm");
        \\const cjsVm = require("vm");
        \\runInThisContext(code);
        \\runNew(code);
        \\nodeVm.Script(code);
        \\compileFunction(code);
        \\cjsVm.runInContext(code, ctx);
        \\
    ;

    const quiet =
        \\import { createContext } from "node:vm";
        \\import otherVm from "./local_vm";
        \\function eval(x) { return x; }
        \\eval("safe");
        \\createContext({});
        \\otherVm.runInThisContext(code);
        \\import("./static.js");
        \\import(`./static.js`);
        \\require("./static.js");
        \\require.resolve(name);
        \\window.setTimeout(run, 0);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, spellings, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
        .{ 6, 1 },
        .{ 7, 1 },
        .{ 8, 1 },
        .{ 9, 1 },
        .{ 10, 1 },
        .{ 11, 1 },
    });
    try testing.expect_anchors(@This(), .javascript, imports, &.{
        .{ 5, 1 },
        .{ 6, 1 },
        .{ 7, 1 },
        .{ 8, 1 },
        .{ 9, 1 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript vm calls through await import and createRequire are reported" {
    const await_import =
        \\export async function f(code) {
        \\    const vm = await import("node:vm");
        \\    return vm.runInContext(code, vm.createContext());
        \\}
        \\
    ;

    const create_require =
        \\import { createRequire } from "node:module";
        \\const nodeRequire = createRequire(import.meta.url);
        \\const vm = nodeRequire("vm");
        \\export function g(code) {
        \\    return new vm.Script(code);
        \\}
        \\
    ;

    const destructured =
        \\export async function h(code, ctx) {
        \\    const { runInContext, runInNewContext: runNew } = await import("node:vm");
        \\    const { default: vmMod } = await import("vm");
        \\    const req = createRequire(import.meta.url);
        \\    const { Script } = req("node:vm");
        \\    let lazyVm = null;
        \\    lazyVm ??= await import("node:vm");
        \\    runInContext(code, ctx);
        \\    runNew(code, ctx);
        \\    vmMod.compileFunction(code);
        \\    new Script(code);
        \\    (await import("node:vm")).runInThisContext(code);
        \\    req("vm").runInThisContext(code);
        \\    lazyVm.runInContext(code, ctx);
        \\}
        \\
    ;

    const quiet =
        \\import { createRequire } from "./fake_module";
        \\export async function safe(code, ctx) {
        \\    const localVm = await import("./local_vm");
        \\    const { runInContext } = await import("./local_vm");
        \\    const { createContext } = await import("node:vm");
        \\    const fakeReq = createRequire();
        \\    const fakeVm = fakeReq("vm");
        \\    localVm.runInContext(code, ctx);
        \\    runInContext(code, ctx);
        \\    createContext({});
        \\    fakeVm.runInContext(code, ctx);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, await_import, &.{.{ 3, 12 }});
    try testing.expect_anchors(@This(), .javascript, create_require, &.{.{ 5, 16 }});
    try testing.expect_anchors(@This(), .javascript, destructured, &.{
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 9 },
        .{ 12, 12 },
        .{ 13, 5 },
        .{ 14, 5 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript eval aliases, value references, bind, and chained hosts are reported" {
    const reported =
        \\var EVAL = eval;
        \\EVAL("foo");
        \\(function (exe) { exe("foo"); })(eval);
        \\const { eval: ev } = globalThis;
        \\ev(s);
        \\window.window.eval("foo");
        \\globalThis.window.eval("foo");
        \\eval.bind(null)(s);
        \\const g = globalThis;
        \\g.eval(s);
        \\
    ;

    const quiet =
        \\function check(fn: Function) {
        \\    if (fn instanceof Function) return Function.prototype.toString.call(fn);
        \\    if (typeof eval !== "undefined" && fn === eval) return "";
        \\    return "";
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 1 },
        .{ 5, 1 },
        .{ 6, 1 },
        .{ 7, 1 },
        .{ 8, 1 },
        .{ 10, 1 },
        .{ 1, 12 },
        .{ 3, 34 },
    });

    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "python eval aliases and value references are reported" {
    const reported =
        \\def run(lines, s):
        \\    e = eval
        \\    e(s)
        \\    list(map(eval, lines))
        \\    f = lambda x, ev=eval: ev(x)
        \\    return f
        \\
    ;

    const quiet =
        \\from re import compile
        \\
        \\
        \\def safe(fn):
        \\    if fn is eval:
        \\        return None
        \\    return compile
        \\
    ;

    try expect_count(.python, reported, 5);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript timer with string concatenation or execScript is reported" {
    const reported =
        \\setTimeout("run(" + id + ")", 0);
        \\window.setTimeout("foo" + bar, 0);
        \\setInterval(prefix + `run()`, 0);
        \\setTimeout.call(null, "a" + b, 0);
        \\setTimeout.apply(null, ["a" + b, 0]);
        \\execScript("run()");
        \\window.execScript("a" + b);
        \\
    ;

    const quiet =
        \\setTimeout(fn, 0);
        \\setTimeout(a + b, 0);
        \\window.setTimeout(() => run(), 0);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
        .{ 6, 1 },
        .{ 7, 1 },
    });

    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "python code, codeop, timeit, cProfile, pdb, imp, and load_module are reported" {
    const source =
        \\import cProfile
        \\import code
        \\import codeop
        \\import imp
        \\import pdb
        \\import timeit
        \\from code import InteractiveConsole as Console
        \\from importlib.machinery import SourceFileLoader
        \\
        \\
        \\def run(s, name, path):
        \\    code.InteractiveInterpreter().runsource(s)
        \\    code.InteractiveConsole().push(s)
        \\    console = Console()
        \\    console.push(s)
        \\    codeop.compile_command(s)
        \\    timeit.timeit(s)
        \\    cProfile.run(s)
        \\    pdb.run(s)
        \\    imp.load_source(name, path)
        \\    SourceFileLoader(name, path).load_module()
        \\
    ;

    const quiet =
        \\def safe(stack, item):
        \\    stack.push(item)
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 15, 5 },
        .{ 16, 5 },
        .{ 17, 5 },
        .{ 18, 5 },
        .{ 19, 5 },
        .{ 20, 5 },
        .{ 21, 5 },
    });

    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript amd require with static literal array stays quiet while computed reports" {
    const quiet =
        \\require(["vs/editor/editor.main"], main);
        \\require(["a", `b`], function (a, b) {});
        \\require([], main);
        \\
    ;

    const reported =
        \\require(["a" + x], main);
        \\require([name], main);
        \\require([`a/${x}`], main);
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
    try expect_count(.javascript, reported, 3);
    try expect_count(.typescript, reported, 3);
}

test "python builtins dunder, getattr, vars, and __dict__ dynamic exec are reported" {
    const reported =
        \\import builtins
        \\import builtins as b
        \\
        \\
        \\def run(s):
        \\    __builtins__.eval(s)
        \\    __builtins__["exec"](s)
        \\    getattr(builtins, "eval")(s)
        \\    vars(builtins)["exec"](s)
        \\    builtins.__dict__["eval"](s)
        \\    b.__dict__["compile"](s, "<x>", "exec")
        \\    fn = getattr(b, "eval")
        \\    fn(s)
        \\
    ;

    const quiet =
        \\import builtins
        \\
        \\
        \\def safe(obj, mapping, x):
        \\    __builtins__["len"](x)
        \\    getattr(builtins, "len")(x)
        \\    getattr(obj, "eval")(x)
        \\    mapping["eval"](x)
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 5 },
        .{ 13, 5 },
    });

    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript function constructor reached through .constructor is reported" {
    const reported =
        \\const AsyncFunction = (async function () {}).constructor;
        \\new AsyncFunction(s);
        \\const GeneratorFunction = function* () {}.constructor;
        \\new GeneratorFunction(s);
        \\Object.getPrototypeOf(async function () {}).constructor(s);
        \\(() => {}).constructor(s)();
        \\
    ;

    const quiet =
        \\const fn = () => {};
        \\const same = fn.constructor === Function;
        \\const obj = {};
        \\obj.constructor();
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 5 },
        .{ 4, 5 },
        .{ 5, 1 },
        .{ 6, 2 },
    });

    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript vm.SourceTextModule is reported" {
    const source =
        \\const vm = require("node:vm");
        \\import { SourceTextModule } from "node:vm";
        \\new vm.SourceTextModule(s);
        \\new SourceTextModule(s);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 3, 5 },
        .{ 4, 5 },
    });
}

test "TIGER-1653 calling the value a python watched call returned does not report again" {
    const source =
        \\from django.utils.module_loading import import_string
        \\
        \\
        \\def build(path, text):
        \\    engine_cls = import_string(path)
        \\    engine = engine_cls(text)
        \\    func = eval(text)
        \\    return func(engine)
        \\
        \\
        \\def alias(text):
        \\    run = eval
        \\    return run(text)
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 5, 18 },
        .{ 7, 12 },
        .{ 13, 12 },
        .{ 12, 11 },
    });
}

test "TIGER-760 except fallback import from another module keeps watched import reporting" {
    const fallback_import =
        \\try:
        \\    from importlib import import_module
        \\except ImportError:
        \\    from mylib import import_module
        \\
        \\
        \\def load(name):
        \\    return import_module(name)
        \\
    ;

    const fallback_as =
        \\try:
        \\    from importlib import import_module
        \\except ImportError:
        \\    from compat import load as import_module
        \\
        \\
        \\def load(name):
        \\    return import_module(name)
        \\
    ;

    const fallback_string =
        \\try:
        \\    from django.utils.module_loading import import_string
        \\except ImportError:
        \\    from compat.loading import import_string
        \\
        \\
        \\def load(path):
        \\    return import_string(path)
        \\
    ;

    const inside_except =
        \\try:
        \\    from importlib import import_module
        \\except ImportError:
        \\    from mylib import import_module
        \\    PLUGIN = import_module("x")
        \\
    ;

    const unconditional =
        \\from importlib import import_module
        \\from mylib import import_module
        \\
        \\
        \\def load(name):
        \\    return import_module(name)
        \\
    ;

    try testing.expect_anchors(@This(), .python, fallback_import, &.{.{ 8, 12 }});
    try testing.expect_anchors(@This(), .python, fallback_as, &.{.{ 8, 12 }});
    try testing.expect_anchors(@This(), .python, fallback_string, &.{.{ 8, 12 }});
    try testing.expect_quiet(@This(), .python, inside_except);
    try testing.expect_quiet(@This(), .python, unconditional);
}

test "TIGER-1271 dynamic default node:module, template literal specifier, and then callback" {
    const default_module =
        \\export async function load(code) {
        \\    const module = (await import("node:module")).default;
        \\    const nodeRequire = module.createRequire(import.meta.url);
        \\    const vm = nodeRequire("vm");
        \\    return new vm.Script(code);
        \\}
        \\
    ;

    const template_specifier =
        \\export async function load(code) {
        \\    const module = (await import(`${"module"}`)).default;
        \\    const nodeRequire = module.createRequire(import.meta.url);
        \\    const vm = nodeRequire("vm");
        \\    return new vm.Script(code);
        \\}
        \\
    ;

    const then_callback =
        \\export function load(code) {
        \\    return import("node:vm").then((vm) => vm.runInThisContext(code));
        \\}
        \\
    ;

    const then_destructured =
        \\export function load(code) {
        \\    return import("node:vm").then(({ runInThisContext }) => runInThisContext(code));
        \\}
        \\
    ;

    const quiet =
        \\export function load(code) {
        \\    return import("./local_vm").then((vm) => vm.runInThisContext(code));
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, default_module, &.{.{ 5, 16 }});
    try testing.expect_anchors(
        @This(),
        .javascript,
        template_specifier,
        &.{ .{ 2, 27 }, .{ 5, 16 } },
    );
    try testing.expect_anchors(@This(), .javascript, then_callback, &.{.{ 2, 43 }});
    try testing.expect_anchors(@This(), .javascript, then_destructured, &.{.{ 2, 61 }});
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "TIGER-1293 qualified and renamed eval value references report in python and javascript" {
    const py_qualified =
        \\import builtins
        \\
        \\results = list(map(builtins.eval, lines))
        \\fns = [builtins.exec]
        \\
    ;

    const py_renamed =
        \\from builtins import eval as ev
        \\
        \\results = list(map(ev, lines))
        \\
    ;

    const js_qualified =
        \\const results = lines.map(window.eval);
        \\callbacks.push(globalThis.eval);
        \\
    ;

    try testing.expect_anchors(@This(), .python, py_qualified, &.{ .{ 3, 20 }, .{ 4, 8 } });
    try testing.expect_anchors(@This(), .python, py_renamed, &.{.{ 3, 20 }});
    try testing.expect_anchors(@This(), .javascript, js_qualified, &.{ .{ 1, 27 }, .{ 2, 16 } });
    try testing.expect_anchors(@This(), .typescript, js_qualified, &.{ .{ 1, 27 }, .{ 2, 16 } });
}

test "TIGER-1295 and TIGER-1717 python profile, Timer, Profile, Pdb, and callable timeit" {
    const siblings =
        \\import cProfile
        \\import pdb
        \\import profile
        \\import timeit
        \\
        \\
        \\def bench(source):
        \\    timeit.Timer(source).timeit(1)
        \\    profile.run(source)
        \\    cProfile.Profile().run(source)
        \\    pdb.Pdb().run(source)
        \\    debugger = pdb.Pdb()
        \\    debugger.run(source)
        \\    timeit.timeit(source)
        \\
    ;

    const callables =
        \\import timeit
        \\
        \\
        \\def work():
        \\    return 1
        \\
        \\
        \\def bench():
        \\    timeit.timeit(work, number=10)
        \\    timeit.timeit(lambda: work(), number=10)
        \\    timeit.timeit(stmt=work, number=10)
        \\    timeit.repeat(work, number=10)
        \\    timeit.Timer(work).timeit(1)
        \\    timeit.timeit("work()", globals=globals(), number=10)
        \\
    ;

    try testing.expect_anchors(@This(), .python, siblings, &.{
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 5 },
        .{ 13, 5 },
        .{ 14, 5 },
    });
    try testing.expect_anchors(@This(), .python, callables, &.{.{ 14, 5 }});
}

test "TIGER-1677 and TIGER-1715 javascript eval member reads and Function type tokens stay quiet" {
    const quiet =
        \\const n = eval.name;
        \\const l = eval.length;
        \\const t = eval.toString();
        \\const k = typeof eval.name;
        \\const h = "name" in eval;
        \\eval.foo(s);
        \\eval.foo?.(s);
        \\Function.foo?.(s);
        \\const p = Function.prototype;
        \\const fn = Function.name;
        \\const ft = Function.toString();
        \\const q = typeof eval;
        \\const has = Function.call.bind(Object.prototype.hasOwnProperty);
        \\expect(cb).toBeInstanceOf(Function);
        \\expect(spy).toHaveBeenCalledWith(jasmine.any(Function));
        \\export const Type = Function;
        \\const props = { type: [String, Function] };
        \\
    ;

    const aliased_call =
        \\const F = Function;
        \\const factory = new F("return 1");
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .typescript, aliased_call, &.{.{ 2, 21 }});
}

test "TIGER-1719 imported global host still reports eval calls" {
    const imported_bracket =
        \\import { global } from "./util";
        \\export function run(body: string) {
        \\    return global["eval"](body);
        \\}
        \\
    ;

    const imported_dot =
        \\import { global } from "./util";
        \\export function run(body) {
        \\    return global.eval(body);
        \\}
        \\
    ;

    const local_shadow =
        \\const global = { eval(body) { return body; } };
        \\export function run(body) {
        \\    return global.eval(body);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, imported_bracket, &.{.{ 3, 12 }});
    try testing.expect_anchors(@This(), .javascript, imported_dot, &.{.{ 3, 12 }});
    try testing.expect_quiet(@This(), .javascript, local_shadow);
}

test {
    _ = @import("no_dynamic_exec_test.zig");
}
