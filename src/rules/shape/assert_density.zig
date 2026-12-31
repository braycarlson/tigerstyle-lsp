const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_testing = @import("../go_testing.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const trivial_assert = @import("../control.zig").trivial_assert;
const Category = scylla.View.Category;
const Context = @import("../context.zig");
const Domains = @import("../assertion.zig").Domains;
const Frame = @import("../frame.zig");
const Function = scylla.View.Function;
const PythonImport = scylla.python.Import;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TokenRange = Context.TokenRange;
const View = scylla.View;

const PytestImports = struct {
    helper_count: u32,
    helpers: [pytest_alias_max][]const u8,
    module_count: u32,
    modules: [pytest_alias_max][]const u8,

    fn collect(pytest: *PytestImports, context: *const Context) void {
        assert(context.source.len <= std.math.maxInt(u32));

        pytest.helper_count = 0;
        pytest.module_count = 1;
        pytest.modules[0] = pytest_module;

        if (context.front.language != .python) return;

        var imports = context.views(.import);

        assert(imports.remaining <= context.front.node_count());

        for (0..imports.remaining) |_| {
            const node = imports.next() orelse break;
            const held = node.python.as_import() orelse continue;

            switch (node.python.kind()) {
                .import => pytest.collect_import(context, held),
                .import_from => pytest.collect_import_from(context, held),
                else => {},
            }
        }
    }

    fn collect_import(
        pytest: *PytestImports,
        context: *const Context,
        held: PythonImport,
    ) void {
        assert(held.view.kind() == .import);

        var aliases = held.aliases();

        assert(aliases.remaining <= context.front.node_count());

        for (0..aliases.remaining) |_| {
            const alias = aliases.next() orelse break;
            if (alias.view.token_first(.dot) != null) continue;

            var identifiers = alias.view.positions_of(.identifier);
            const first = identifiers.next() orelse continue;
            if (!std.mem.eql(u8, context.front_text(first), pytest_module)) continue;

            const bound = alias.asname_token() orelse continue;

            pytest.add_module(context.front_text(bound));
        }
    }

    fn collect_import_from(
        pytest: *PytestImports,
        context: *const Context,
        held: PythonImport,
    ) void {
        assert(held.view.kind() == .import_from);

        if (held.level() != 0) return;
        if (!imports_from_pytest(context, held)) return;

        var aliases = held.aliases();

        assert(aliases.remaining <= context.front.node_count());

        for (0..aliases.remaining) |_| {
            const alias = aliases.next() orelse break;
            var identifiers = alias.view.positions_of(.identifier);
            const first = identifiers.next() orelse continue;
            const original = context.front_text(first);
            if (!scan.word_in(&pytest_helpers, original)) continue;

            const bound = alias.asname_token() orelse first;

            pytest.add_helper(context.front_text(bound));
        }
    }

    fn add_module(pytest: *PytestImports, name: []const u8) void {
        assert(name.len > 0);
        assert(pytest.module_count <= pytest_alias_max);

        if (pytest.has_module(name)) return;
        if (pytest.module_count == pytest_alias_max) return;

        pytest.modules[pytest.module_count] = name;
        pytest.module_count += 1;
    }

    fn add_helper(pytest: *PytestImports, name: []const u8) void {
        assert(name.len > 0);
        assert(pytest.helper_count <= pytest_alias_max);

        if (pytest.has_helper(name)) return;
        if (pytest.helper_count == pytest_alias_max) return;

        pytest.helpers[pytest.helper_count] = name;
        pytest.helper_count += 1;
    }

    fn has_module(pytest: *const PytestImports, name: []const u8) bool {
        assert(name.len > 0);
        assert(pytest.module_count <= pytest_alias_max);

        for (pytest.modules[0..pytest.module_count]) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }

        return false;
    }

    fn has_helper(pytest: *const PytestImports, name: []const u8) bool {
        assert(name.len > 0);
        assert(pytest.helper_count <= pytest_alias_max);

        for (pytest.helpers[0..pytest.helper_count]) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }

        return false;
    }
};

const ZigAlias = struct {
    kind: Kind,
    name: []const u8,
    scope: Span,
    target: []const u8,

    const Kind = enum {
        debug_ns,
        function,
        std_ns,
        testing_ns,
    };
};

pub const ZigAliases = struct {
    count: u32,
    entries: [zig_aliases_max]ZigAlias,
    source_length: u32,

    pub fn collect(aliases: *ZigAliases, context: *const Context) void {
        assert(context.source.len <= std.math.maxInt(u32));

        aliases.count = 0;
        aliases.source_length = @intCast(context.source.len);

        if (context.front.language != .zig) return;

        for (0..alias_pass_max) |_| {
            const before = aliases.count;

            aliases.collect_namespaces(context);

            if (aliases.count == before) break;
        }

        for (0..alias_pass_max) |_| {
            const before = aliases.count;

            aliases.collect_functions(context);

            if (aliases.count == before) break;
        }

        assert(aliases.count <= zig_aliases_max);
    }

    fn collect_namespaces(aliases: *ZigAliases, context: *const Context) void {
        assert(context.front.language == .zig);

        var declarations = context.views(.declaration);

        assert(declarations.remaining <= context.front.node_count());

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;
            const declaration = node.as_declaration() orelse continue;
            if (!declaration.is_constant()) continue;

            const name_position = declaration.name_token() orelse continue;
            const value = declaration.value() orelse continue;
            const name = context.front_text(name_position);
            const spelled = scan.trim_ascii(value.text(context.source));
            const offset = node.span().offset;
            const scope = scope_of(context, node);

            if (aliases.is_std_path(spelled, offset)) {
                aliases.add(&.{ .kind = .std_ns, .name = name, .scope = scope, .target = "" });

                continue;
            }

            if (aliases.is_testing_path(spelled, offset)) {
                aliases.add(&.{ .kind = .testing_ns, .name = name, .scope = scope, .target = "" });

                continue;
            }

            if (aliases.is_debug_path(spelled, offset)) {
                aliases.add(&.{ .kind = .debug_ns, .name = name, .scope = scope, .target = "" });
            }
        }
    }

    fn collect_functions(aliases: *ZigAliases, context: *const Context) void {
        assert(context.front.language == .zig);

        var declarations = context.views(.declaration);

        assert(declarations.remaining <= context.front.node_count());

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;
            const declaration = node.as_declaration() orelse continue;
            if (!declaration.is_constant()) continue;

            const name_position = declaration.name_token() orelse continue;
            const value = declaration.value() orelse continue;
            const name = context.front_text(name_position);
            const spelled = scan.trim_ascii(value.text(context.source));
            const offset = node.span().offset;
            const target = aliases.resolved_value(spelled, offset) orelse continue;

            aliases.add(&.{
                .kind = .function,
                .name = name,
                .scope = scope_of(context, node),
                .target = target,
            });
        }
    }

    fn resolved_value(aliases: *const ZigAliases, spelled: []const u8, offset: u32) ?[]const u8 {
        assert(aliases.count <= zig_aliases_max);
        assert(offset <= aliases.source_length);

        if (spelled.len == 0) return null;

        if (std.mem.findScalarLast(u8, spelled, '.')) |dot| {
            const qualifier = scan.trim_ascii(spelled[0..dot]);
            const member = scan.trim_ascii(spelled[dot + 1 ..]);

            assert(dot < spelled.len);

            if (member.len == 0) return null;

            if (aliases.is_testing_path(qualifier, offset)) {
                if (scan.word_in(&zig_expectations, member)) return member;
            }

            if (aliases.is_debug_path(qualifier, offset)) {
                if (std.mem.eql(u8, member, assert_word)) return assert_word;
            }

            return null;
        }

        return aliases.function_target(spelled, offset);
    }

    fn add(aliases: *ZigAliases, entry: *const ZigAlias) void {
        assert(entry.name.len > 0);
        assert(aliases.count <= zig_aliases_max);

        for (aliases.entries[0..aliases.count]) |held| {
            if (held.kind != entry.kind) continue;
            if (!std.meta.eql(held.scope, entry.scope)) continue;
            if (std.mem.eql(u8, held.name, entry.name)) return;
        }

        if (aliases.count == zig_aliases_max) return;

        aliases.entries[aliases.count] = entry.*;
        aliases.count += 1;
    }

    fn is_std_path(aliases: *const ZigAliases, path: []const u8, offset: u32) bool {
        assert(aliases.count <= zig_aliases_max);
        assert(offset <= aliases.source_length);

        if (path.len == 0) return false;
        if (std.mem.eql(u8, path, std_word)) return true;
        if (std.mem.eql(u8, path, std_import)) return true;

        assert(path.len > 0);

        return aliases.has_kind(.std_ns, path, offset);
    }

    fn is_testing_path(aliases: *const ZigAliases, path: []const u8, offset: u32) bool {
        assert(aliases.count <= zig_aliases_max);

        if (path.len == 0) return false;
        if (aliases.has_kind(.testing_ns, path, offset)) return true;
        if (!std.mem.endsWith(u8, path, testing_suffix)) return false;

        const prefix = scan.trim_ascii(path[0 .. path.len - testing_suffix.len]);

        assert(prefix.len < path.len);

        return aliases.is_std_path(prefix, offset);
    }

    fn is_debug_path(aliases: *const ZigAliases, path: []const u8, offset: u32) bool {
        assert(aliases.count <= zig_aliases_max);

        if (path.len == 0) return false;
        if (aliases.has_kind(.debug_ns, path, offset)) return true;
        if (!std.mem.endsWith(u8, path, debug_suffix)) return false;

        const prefix = scan.trim_ascii(path[0 .. path.len - debug_suffix.len]);

        assert(prefix.len < path.len);

        return aliases.is_std_path(prefix, offset);
    }

    fn has_kind(
        aliases: *const ZigAliases,
        kind: ZigAlias.Kind,
        name: []const u8,
        offset: u32,
    ) bool {
        assert(name.len > 0);
        assert(aliases.count <= zig_aliases_max);
        assert(offset <= aliases.source_length);

        for (aliases.entries[0..aliases.count]) |held| {
            if (held.kind != kind) continue;
            if (!held.scope.contains(offset)) continue;
            if (std.mem.eql(u8, held.name, name)) return true;
        }

        return false;
    }

    fn function_target(aliases: *const ZigAliases, name: []const u8, offset: u32) ?[]const u8 {
        assert(name.len > 0);
        assert(aliases.count <= zig_aliases_max);
        assert(offset <= aliases.source_length);

        var best: ?ZigAlias = null;

        for (aliases.entries[0..aliases.count]) |held| {
            if (held.kind != .function) continue;
            if (!held.scope.contains(offset)) continue;
            if (!std.mem.eql(u8, held.name, name)) continue;

            if (best) |current| {
                if (held.scope.length >= current.scope.length) continue;
            }

            best = held;
        }

        const found = best orelse return null;

        return found.target;
    }
};

const LambdaState = struct {
    aliases: *const ZigAliases,
    assertions: *u32,
    functions: *u32,
    memo: *trivial_assert.Memo,
    pytest: *const PytestImports,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"The assertion density of the code must average a minimum of two " ++
                "assertions per function.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 5: \"The assertion density of the code should average to a " ++
                "minimum of two assertions per function. [...] Any assertion for which a static " ++
                "checking tool can prove that it can never fail or never hold violates this " ++
                "rule. (I.e., it is not possible to satisfy the rule by adding unhelpful " ++
                "\"assert(true)\" statements.)\"",
        },
    },
    .code = "TS004",
    .default_on = false,
    .description = "A function carries at least two assertions on average, covering its " ++
        "preconditions and its postconditions.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "assert-density",
    .severity = .information,
    .summary = "A function needs at least `assertions_per_function_min` assertions",
    .url = "",
};

const alias_pass_max: u32 = 3;
const assert_word = "assert";
const async_word = "async";
const debug_suffix = ".debug";
const guard_depth_max: u32 = 4;
const import_builtin = "@import";
const label_depth_max: u32 = 16;
const odin_comptime_assert = "#assert";
const panic_names = [_][]const u8{ "@compileError", "@panic", "panic" };
const panic_paths = [_][]const u8{ "core::panic", "std.debug.panic", "std::panic" };
const pytest_alias_max: u32 = 16;
const pytest_helpers = [_][]const u8{ "fail", "raises", "warns" };
const pytest_module = "pytest";
const python_format_methods = [_][]const u8{ "__repr__", "__str__" };
const python_self_word = "self";
const receiver_chain_max: u32 = 16;
const std_import = "@import(\"std\")";
const std_word = "std";
const stub_body = "...";

const statement_categories = [_]Category{
    .assignment,
    .branch,
    .call,
    .declaration,
    .except,
    .expression,
    .function,
    .loop,
    .match,
    .@"return",
    .@"struct",
    .@"try",
};

const terminated_categories = [_]Category{ .assignment, .call, .expression };
const testing_suffix = ".testing";
const unreachable_word = "unreachable";
const zig_aliases_max: u32 = 128;

const zig_expectations = [_][]const u8{
    "expect",
    "expectApproxEqAbs",
    "expectApproxEqRel",
    "expectEqual",
    "expectEqualDeep",
    "expectEqualSentinel",
    "expectEqualSlices",
    "expectEqualStrings",
    "expectError",
    "expectFmt",
    "expectStringEndsWith",
    "expectStringStartsWith",
};

comptime {
    for (panic_names[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, panic_names[index], name));
    }
}

pub fn run(context: *const Context, sink: *Sink) void {
    var aliases: ZigAliases = undefined;
    var assertions: u32 = 0;
    var functions: u32 = 0;
    var memo: trivial_assert.Memo = .empty;
    var pytest: PytestImports = undefined;
    var views = context.views(.function);

    aliases.collect(context);
    pytest.collect(context);

    for (0..views.remaining) |_| {
        const function = views.next() orelse break;
        const held = function.as_function() orelse continue;

        if (held.body() == null) continue;
        if (support.formats_for_a_trait(context, function)) continue;
        if (formats_for_python_data_model(context, function)) continue;

        if (context.front.language != .zig) {
            if (!has_enclosing_callable(function)) {
                assertions +|= assertions_in(context, &aliases, &pytest, function, &memo);
            }
        }

        if (statements_of(context, held) > 0) functions += 1;
    }

    const state = LambdaState{
        .aliases = &aliases,
        .assertions = &assertions,
        .functions = &functions,
        .memo = &memo,
        .pytest = &pytest,
    };

    const declares_plainly = context.front.language == .go or context.front.language == .odin;
    const scripted = context.front.language == .javascript or context.front.language == .typescript;

    if (scripted) {
        count_script_arrows(context, &state);
    } else if (declares_plainly) {
        count_package_literals(context, &state);
    } else {}

    assertions +|= zig_file_assertions_in(context, &aliases, &pytest, &memo);
    assertions +|= rust_const_assertions_in(context, &aliases, &pytest, &memo);
    assertions +|= odin_file_assertions_in(context, &memo);
    assertions +|= raise_guards_in(context);

    if (functions == 0) return;

    const wanted = context.settings.thresholds.assertions_per_function_min;
    const required = functions *| wanted;

    assert(required >= functions);

    if (assertions >= required) return;

    assert(assertions < required);

    const assertion_noun = if (assertions == 1) "assertion" else "assertions";
    const function_noun = if (functions == 1) "function" else "functions";

    sink.report_formatted(
        Span.empty,
        "the file carries {d} {s} across {d} {s}, under the {d} the style asks for",
        .{ assertions, assertion_noun, functions, function_noun, required },
    );
}

pub fn zig_statement_is_assertion(
    context: *const Context,
    aliases: *const ZigAliases,
    statement: View,
    memo: *trivial_assert.Memo,
) bool {
    assert(context.front.language == .zig);
    assert(statement == .zig);
    assert(statement.span().end() <= context.source.len);

    var current = statement;

    for (0..4) |_| {
        switch (current.zig.kind()) {
            .unreachable_literal => return true,
            .@"comptime", .@"try" => current = current.child_first() orelse return false,
            .builtin_call, .call => break,
            else => return false,
        }
    }

    const call = current.as_call() orelse return false;
    const named = call.name_token() orelse return false;
    const index = context.lexer_index_at(context.front_token(named).offset) orelse return false;
    _ = zig_assertion_target(context, aliases, index) orelse return false;
    return !trivial_assert.proves_cannot_fail(context, index, memo);
}

fn count_script_arrows(context: *const Context, state: *const LambdaState) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);

    var lambdas = context.views(.lambda);

    assert(lambdas.remaining <= context.front.node_count());

    for (0..lambdas.remaining) |_| {
        const lambda = lambdas.next() orelse break;
        const held = lambda.as_function() orelse continue;
        const body = held.body() orelse continue;

        if (!has_enclosing_callable(lambda)) {
            state.assertions.* +|= assertions_in(
                context,
                state.aliases,
                state.pytest,
                lambda,
                state.memo,
            );
        }

        if (body.category() != .block) continue;
        if (statements_of(context, held) > 0) state.functions.* += 1;
    }
}

fn count_package_literals(context: *const Context, state: *const LambdaState) void {
    assert(context.front.language == .go or context.front.language == .odin);

    var lambdas = context.views(.lambda);

    assert(lambdas.remaining <= context.front.node_count());

    for (0..lambdas.remaining) |_| {
        const lambda = lambdas.next() orelse break;
        if (has_enclosing_callable(lambda)) continue;
        if (support.bound_name_of(context, lambda) == null) continue;

        const held = lambda.as_function() orelse continue;
        if (held.body() == null) continue;

        state.assertions.* +|= assertions_in(
            context,
            state.aliases,
            state.pytest,
            lambda,
            state.memo,
        );

        if (statements_of(context, held) > 0) state.functions.* += 1;
    }
}

fn has_enclosing_callable(node: View) bool {
    assert(node.index() < node.node_count());

    if (node.ancestor_of(.function) != null) return true;

    return switch (node) {
        .go, .javascript, .odin => node.ancestor_of(.lambda) != null,
        else => false,
    };
}

fn formats_for_python_data_model(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.index() < context.front.node_count());

    if (function != .python) return false;
    if (function.category() != .function) return false;

    const held = function.as_function() orelse return false;
    const token = held.name_token() orelse return false;
    if (!scan.word_in(&python_format_methods, context.front_text(token))) return false;
    if (!is_direct_python_class_method(function)) return false;
    if (support.is_static_method(context, function)) return false;

    var parameters = held.parameters();
    const first = parameters.next() orelse return false;
    if (parameters.next() != null) return false;
    if (first.variadic) return false;

    const name = first.name orelse return false;
    if (!std.mem.eql(u8, context.front_text(name), python_self_word)) return false;

    const defined = function.python.as_function() orelse return false;
    const argument = first.node.python.as_argument() orelse return false;

    return switch (defined.parameter_class(&argument)) {
        .positional, .positional_only => true,
        .keyword, .keyword_rest, .positional_rest => false,
    };
}

fn is_direct_python_class_method(function: View) bool {
    assert(function == .python);
    assert(function.category() == .function);

    var ancestors = function.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return false;

        switch (ancestor.category()) {
            .@"struct" => return true,
            .function, .lambda => return false,
            else => {},
        }
    }

    return false;
}

fn zig_file_assertions_in(
    context: *const Context,
    aliases: *const ZigAliases,
    pytest: *const PytestImports,
    memo: *trivial_assert.Memo,
) u32 {
    if (context.front.language != .zig) return 0;

    const root = context.front.root() orelse return 0;
    const count = assertions_in(context, aliases, pytest, root, memo);

    assert(root.index() < context.front.node_count());
    assert(count <= @as(u64, context.tokens.len) + context.front.node_count());

    return count;
}

fn rust_const_assertions_in(
    context: *const Context,
    aliases: *const ZigAliases,
    pytest: *const PytestImports,
    memo: *trivial_assert.Memo,
) u32 {
    if (context.front.language != .rust) return 0;

    var declarations = context.views(.declaration);
    var blocks = context.views(.block);
    var count: u32 = 0;

    for (0..declarations.remaining) |_| {
        const node = declarations.next() orelse break;
        if (!is_rust_const_item(node)) continue;
        if (node.ancestor_of(.function) != null) continue;
        if (has_rust_const_ancestor(node)) continue;

        count +|= assertions_in(context, aliases, pytest, node, memo);
    }

    for (0..blocks.remaining) |_| {
        const node = blocks.next() orelse break;
        if (node.rust.kind() != .expr_const) continue;
        if (node.ancestor_of(.function) != null) continue;
        if (has_rust_const_ancestor(node)) continue;

        count +|= assertions_in(context, aliases, pytest, node, memo);
    }

    assert(count <= @as(u64, context.tokens.len) + context.front.node_count());

    return count;
}

fn is_rust_const_item(node: View) bool {
    assert(node == .rust);
    assert(node.index() < node.node_count());

    return switch (node.rust.kind()) {
        .assoc_const, .impl_item_const, .item_const, .trait_item_const => true,
        else => false,
    };
}

fn has_rust_const_ancestor(node: View) bool {
    assert(node == .rust);
    assert(node.index() < node.node_count());

    var ancestors = node.ancestors();

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse break;
        if (is_rust_const_item(ancestor)) return true;
        if (ancestor.rust.kind() == .expr_const) return true;
    }

    return false;
}

fn odin_file_assertions_in(context: *const Context, memo: *trivial_assert.Memo) u32 {
    if (context.front.language != .odin) return 0;

    var count: u32 = 0;

    for (context.tokens, 0..) |token, raw| {
        if (!token.is_keyword(.assert)) continue;
        if (!std.mem.eql(u8, context.text(token), odin_comptime_assert)) continue;
        if (context.function_at(token.offset) != null) continue;

        const index: u32 = @intCast(raw);
        if (trivial_assert.proves_cannot_fail(context, index, memo)) continue;

        count += 1;
    }

    assert(count <= context.tokens.len);

    return count;
}

fn scope_of(context: *const Context, node: View) Span {
    assert(node.index() < context.front.node_count());

    if (node.parent()) |parent| {
        assert(parent.span().contains(node.span().offset));

        return parent.span();
    }

    return .{ .length = @intCast(context.source.len), .offset = 0 };
}

fn imports_from_pytest(context: *const Context, held: PythonImport) bool {
    assert(held.view.kind() == .import_from);

    var positions = held.view.positions();
    var count: u32 = 0;
    var started = false;

    for (0..held.view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = held.view.token_kind(position);

        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind == .dot) return false;
        if (kind != .identifier) continue;
        if (!std.mem.eql(u8, context.front_text(position), pytest_module)) return false;

        count += 1;
    }

    assert(count <= held.view.raw.len);

    return count == 1;
}

fn assertions_in(
    context: *const Context,
    aliases: *const ZigAliases,
    pytest: *const PytestImports,
    function: View,
    memo: *trivial_assert.Memo,
) u32 {
    assert(function.span().end() <= context.source.len);

    const span = function.span();
    const token_count: u32 = @intCast(context.tokens.len);
    const first = context.lexer_index_from(span.offset);
    const last = @min(context.lexer_index_from(span.end()), token_count);

    assert(first <= last);

    const count = if (context.front.language == .zig)
        zig_assertions_in(context, aliases, .{ .end = last, .start = first }, memo)
    else
        other_assertions_in(context, pytest, .{ .end = last, .start = first }, memo);

    assert(count <= last - first);

    return count +| guarded_panics_in(context, function);
}

fn zig_assertions_in(
    context: *const Context,
    aliases: *const ZigAliases,
    range: TokenRange,
    memo: *trivial_assert.Memo,
) u32 {
    assert(context.front.language == .zig);
    assert(range.start <= range.end);

    var count: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, raw| {
        const index: u32 = @intCast(raw);

        if (token.is_keyword(.assert)) {
            if (std.mem.eql(u8, context.text(token), unreachable_word)) {
                count += 1;

                continue;
            }
        }

        _ = zig_assertion_target(context, aliases, index) orelse continue;
        if (trivial_assert.proves_cannot_fail(context, index, memo)) continue;

        count += 1;
    }

    assert(count <= range.end - range.start);

    return count;
}

fn other_assertions_in(
    context: *const Context,
    pytest: *const PytestImports,
    range: TokenRange,
    memo: *trivial_assert.Memo,
) u32 {
    assert(context.front.language != .zig);
    assert(range.start <= range.end);

    var count: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, raw| {
        const index: u32 = @intCast(raw);

        if (token.is_keyword(.assert)) {
            if (defines_a_function(context, index)) continue;
            if (trivial_assert.proves_cannot_fail(context, index, memo)) continue;

            count += 1;

            continue;
        }

        if (context.front.language == .python) {
            if (calls_pytest_helper(context, pytest, index)) count += 1;
        }
    }

    assert(count <= range.end - range.start);

    return count;
}

fn zig_assertion_target(
    context: *const Context,
    aliases: *const ZigAliases,
    index: u32,
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    if (token.kind != .identifier) {
        if (!token.is_keyword(.assert)) return null;
    }

    if (!calls_next(context, index)) return null;
    if (defines_a_function(context, index)) return null;

    const text = context.text(token);
    const previous = stream.significant_previous(context.tokens, index);

    if (previous) |dot| {
        if (context.tokens[dot].is_punctuation(.dot)) {
            const receiver_span = zig_receiver_span(context, dot) orelse return null;
            const receiver = scan.trim_ascii(context.span_text(receiver_span));

            if (scan.word_in(&zig_expectations, text)) {
                if (aliases.is_testing_path(receiver, token.offset)) return text;

                return null;
            }

            if (std.mem.eql(u8, text, assert_word)) {
                if (aliases.is_debug_path(receiver, token.offset)) return assert_word;
            }

            return null;
        }
    }

    if (aliases.function_target(text, token.offset)) |target| return target;
    if (std.mem.eql(u8, text, assert_word)) return assert_word;
    return null;
}

fn zig_receiver_span(context: *const Context, dot: u32) ?Span {
    assert(dot < context.tokens.len);
    assert(context.tokens[dot].is_punctuation(.dot));

    const end_index = stream.significant_previous(context.tokens, dot) orelse return null;
    var cursor = dot;
    var start = dot;

    for (0..receiver_chain_max) |_| {
        const previous = stream.significant_previous(context.tokens, cursor) orelse break;
        const token = context.tokens[previous];

        if (token.kind == .identifier) {
            start = previous;
            cursor = previous;
        } else if (token.is_punctuation(.paren_close)) {
            const open = context.pairs.partner_of(previous) orelse return null;
            const callee = stream.significant_previous(context.tokens, open) orelse return null;
            if (!std.mem.eql(u8, context.text(context.tokens[callee]), import_builtin)) return null;

            start = callee;
            cursor = callee;
        } else {
            return null;
        }

        const before = stream.significant_previous(context.tokens, cursor) orelse break;
        if (!context.tokens[before].is_punctuation(.dot)) break;

        cursor = before;
    }

    if (start == dot) return null;

    assert(start <= end_index);

    return Span.between(.{
        .start = context.tokens[start].offset,
        .stop = context.tokens[end_index].end(),
    });
}

fn calls_pytest_helper(
    context: *const Context,
    pytest: *const PytestImports,
    index: u32,
) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind != .identifier) return false;
    if (!calls_next(context, index)) return false;
    if (defines_a_function(context, index)) return false;

    const text = context.text(token);
    const previous = stream.significant_previous(context.tokens, index);

    if (previous) |dot| {
        if (context.tokens[dot].is_punctuation(.dot)) {
            if (!scan.word_in(&pytest_helpers, text)) return false;

            const owner = stream.significant_previous(context.tokens, dot) orelse return false;
            if (context.tokens[owner].kind != .identifier) return false;

            if (stream.significant_previous(context.tokens, owner)) |before| {
                if (context.tokens[before].is_punctuation(.dot)) return false;
            }

            return pytest.has_module(context.text(context.tokens[owner]));
        }
    }

    return pytest.has_helper(text);
}

fn calls_next(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const next = context.significant_after(index) orelse return false;

    assert(next > index);

    return context.tokens[next].is_punctuation(.paren_open);
}

fn defines_a_function(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const previous = stream.significant_previous(context.tokens, index) orelse return false;

    assert(previous < index);

    if (context.tokens[previous].is_keyword(.function)) return true;
    if (!context.tokens[previous].is_punctuation(.star)) return false;

    const before = stream.significant_previous(context.tokens, previous) orelse return false;

    return context.tokens[before].is_keyword(.function);
}

fn guarded_panics_in(context: *const Context, function: View) u32 {
    assert(function.span().end() <= context.source.len);

    var calls = support.calls_within(context, function.span());
    var count: u32 = 0;

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const is_panic = names_a_panic(context, call) and named_a_panic(context, call);

        if (!is_panic) {
            if (!go_testing.fails(context, call)) continue;
        }

        if (guarded_without_an_else(context, call)) count += 1;
    }

    assert(count <= calls.positions.len);

    return count;
}

fn names_a_panic(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const callee = callee_text(context, call);
    if (scan.word_in(&panic_names, callee)) return true;
    if (scan.word_in(&panic_paths, callee)) return true;

    const separator = std.mem.findScalar(u8, callee, '.') orelse return false;
    const target = context.tables.alias_of(callee[0..separator]) orelse return false;
    const qualifier = context.span_text(target);
    const rest = callee[separator..];

    assert(separator > 0);
    assert(rest.len < callee.len);

    for (panic_paths) |path| {
        if (path.len != qualifier.len + rest.len) continue;
        if (!std.mem.startsWith(u8, path, qualifier)) continue;
        if (std.mem.eql(u8, path[qualifier.len..], rest)) return true;
    }

    return false;
}

fn named_a_panic(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const held = call.as_call() orelse return true;
    const named = held.name_token() orelse return true;

    return scan.word_in(&panic_names, context.front_text(named));
}

fn callee_text(context: *const Context, call: View) []const u8 {
    assert(call.category() == .call);

    const callee = callee_of(call) orelse return leading_text(context, call);

    assert(callee.index() > call.index());

    return callee.text(context.source);
}

fn callee_of(call: View) ?View {
    assert(call.category() == .call);

    const held = call.as_call() orelse return null;
    return held.callee();
}

fn leading_text(context: *const Context, call: View) []const u8 {
    assert(call.span().end() <= context.source.len);
    assert(call.category() == .call);

    const body = context.tokens_in(call.span());
    if (body.len == 0) return "";

    assert(body[0].offset >= call.span().offset);
    assert(body[0].end() <= context.source.len);

    return context.text(body[0]);
}

fn guarded_without_an_else(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    var current = call.parent();

    for (0..guard_depth_max) |_| {
        const held = current orelse return false;

        assert(held.index() < call.index());

        if (held.category() == .branch) return guards_alone(context, held);

        const passes = held.category() == .block or held.category() == .expression;
        if (!passes) return false;

        current = held.parent();
    }

    return false;
}

fn guards_alone(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);

    const tokens = context.front.tokens();
    const first = branch.token_start();

    assert(first <= tokens.len);

    if (first == tokens.len) return false;
    if (!tokens[first].is_keyword(.branch)) return false;

    if (first > 0) {
        if (tokens[first - 1].is_keyword(.branch_else)) return false;
    }

    if (branch.holds(.branch)) return false;
    return !holds_an_else(context, branch);
}

fn holds_an_else(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);

    const tokens = context.front.tokens();
    var positions = branch.positions();
    var children = branch.children();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        assert(position < tokens.len);

        if (tokens[position].is_keyword(.branch_else)) return true;
    }

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const first = child.token_start();

        assert(first <= tokens.len);

        if (first == tokens.len) continue;
        if (tokens[first].is_keyword(.branch_else)) return true;
    }

    return false;
}

fn raise_guards_in(context: *const Context) u32 {
    if (context.front.language != .python) return 0;

    var branches = context.views(.branch);
    var count: u32 = 0;

    for (0..branches.remaining) |_| {
        const branch = branches.next() orelse break;
        if (branch.ancestor_of(.function) == null) continue;
        if (excluded_by_python_data_model(context, branch)) continue;
        if (!Domains.is_guard(context, branch)) continue;
        if (nested_in_a_guard(context, branch)) continue;

        count += 1;
    }

    assert(count <= context.front.nodes_of(.branch).len);

    return count;
}

fn excluded_by_python_data_model(context: *const Context, branch: View) bool {
    assert(context.front.language == .python);
    assert(branch.category() == .branch);

    var above = branch.ancestor_of(.function);

    for (0..branch.index()) |_| {
        const function = above orelse break;
        if (formats_for_python_data_model(context, function)) return true;

        above = function.ancestor_of(.function);
    }

    return false;
}

fn nested_in_a_guard(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);

    const body = branch.parent() orelse return false;
    if (body.category() != .block) return false;

    const outer = body.parent() orelse return false;
    if (outer.category() != .branch) return false;

    assert(outer.index() < branch.index());

    return Domains.is_guard(context, outer);
}

fn statements_of(context: *const Context, function: Function) u32 {
    assert(function.view.span().end() <= context.source.len);

    const body = function.body() orelse return 0;
    const macros = macros_of(context, function.view);
    var children = body.children();
    var count: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (is_statement(context, child)) count += 1;
    }

    assert(count <= context.tokens.len);
    assert(macros <= context.tokens.len);

    return count +| macros;
}

fn is_statement(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    var current = node;

    if (current == .javascript) {
        for (0..label_depth_max) |_| {
            if (current.javascript.kind() != .labeled_statement) break;

            var children = current.children();
            _ = children.next() orelse return false;
            current = children.next() orelse return false;
        }

        if (current.javascript.kind() == .with_statement) return true;

        if (current.index() != node.index()) {
            if (current.javascript.kind() == .statement_block) return true;
        }
    }

    const category = current.category();

    assert(current.token_start() <= current.token_end());

    if (category == .block) {
        return current == .zig or current == .rust or opens_a_context(context, current);
    }

    if (current == .zig) {
        if (current.zig.kind() == .unreachable_literal) return true;
    }

    if (current == .rust) {
        if (category == .lambda) return true;
        if (category == .name) return true;
        if (category == .value) return true;
    }

    if (std.mem.findScalar(Category, &statement_categories, category) == null) return false;
    if (does_nothing(context, current)) return false;

    const terminated = std.mem.findScalar(Category, &terminated_categories, category) != null;
    if (!terminated) return true;
    if (current == .rust) return true;
    if (!context.grammar.statements_end_with_semicolon) return true;

    if (position_last(current)) |position| {
        if (context.front_token(position).is_punctuation(.semicolon)) return true;
    }

    const end = current.token_end();

    assert(end <= context.front.tokens().len);

    if (end >= context.front.tokens().len) return false;
    return context.front_token(end).is_punctuation(.semicolon);
}

fn does_nothing(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    if (context.front.language != .python) return false;
    if (node.category() != .expression) return false;

    const raw = context.tokens_in(node.span());
    const trimmed = trim_trailing_trivia(raw);
    if (trimmed.len == 0) return false;

    if (trimmed.len == 1) {
        if (std.mem.eql(u8, context.text(trimmed[0]), stub_body)) return true;
    }

    if (is_raise_not_implemented(context, trimmed)) return true;

    for (trimmed) |token| {
        if (token.kind != .string) return false;
    }

    return true;
}

fn trim_trailing_trivia(tokens: []const scylla.Token) []const scylla.Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var end = tokens.len;

    for (0..tokens.len) |_| {
        if (end == 0) break;
        if (scylla.Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    return tokens[0..end];
}

fn is_raise_not_implemented(context: *const Context, tokens: []const scylla.Token) bool {
    assert(context.front.language == .python);
    assert(tokens.len <= context.tokens.len);

    if (tokens.len < 2) return false;
    if (!std.mem.eql(u8, context.text(tokens[0]), "raise")) return false;

    var after: usize = 0;

    const qualified = tokens.len >= 4 and
        std.mem.eql(u8, context.text(tokens[1]), "builtins") and
        tokens[2].is_punctuation(.dot) and
        std.mem.eql(u8, context.text(tokens[3]), "NotImplementedError");

    if (std.mem.eql(u8, context.text(tokens[1]), "NotImplementedError")) {
        after = 2;
    } else if (qualified) {
        after = 4;
    } else {
        return false;
    }

    if (after == tokens.len) return true;
    if (!tokens[after].is_punctuation(.paren_open)) return false;

    const open = context.lexer_index_from(tokens[after].offset);
    const close = context.pairs.partner_of(open) orelse return false;

    return context.tokens[close].offset == tokens[tokens.len - 1].offset;
}

fn opens_a_context(context: *const Context, node: View) bool {
    assert(node.category() == .block);

    const words = context.conventions.context_words;
    if (words.len == 0) return false;

    const header = Frame.header_of(context, node);
    if (header >= context.tokens.len) return false;
    if (scan.word_listed(words, context.text(context.tokens[header]))) return true;
    if (header + 1 >= context.tokens.len) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[header]), async_word)) return false;
    return scan.word_listed(words, context.text(context.tokens[header + 1]));
}

fn position_last(node: View) ?u32 {
    assert(node.token_start() <= node.token_end());

    var positions = node.positions();
    var last: ?u32 = null;

    for (0..positions.remaining) |_| {
        last = positions.next() orelse break;
    }

    if (last) |position| assert(position < node.token_end());
    assert(positions.remaining == 0);

    return last;
}

fn macros_of(context: *const Context, node: View) u32 {
    assert(node.span().end() <= context.source.len);

    if (!context.conventions.macros_invoke_with_bang) return 0;

    const body = context.tokens_in(node.span());
    var count: u32 = 0;

    assert(body.len <= context.tokens.len);

    for (body, 0..) |token, index| {
        if (index == 0) continue;
        if (!token.is_punctuation(.bang)) continue;

        const before = body[index - 1];
        const invokes = before.kind == .identifier or before.is_keyword(.assert);

        if (invokes) count += 1;
    }

    if (body.len > 0) assert(count < body.len);

    return count;
}

fn expect_one(language: scylla.Language, source: []const u8, wanted: ?[]const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);

    if (wanted) |text| assert(text.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    if (wanted) |text| try std.testing.expect(std.mem.find(u8, findings.message(0), text) != null);
}

fn repeated(gpa: std.mem.Allocator, opening: []const u8) ![]u8 {
    assert(opening.len > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, opening);

    for (0..12) |_| try source.appendSlice(gpa, "    let value = 1;\n");

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

test "a zig assertion alias declared inside a function is no assertion" {
    const source = "const std = @import(\"std\");\n\nfn read(x: u8) !void {\n" ++
        "    const expect = std.testing.expect;\n    try expect(x > 0);\n}\n\n" ++
        "fn write(x: u8) void {\n    const assert = std.debug.assert;\n    assert(x > 1);\n}\n";

    try expect_one(.zig, source, "carries 2 assertions across 2 functions");
}

test "a zig expectation called through a file alias counts" {
    const source = "const expect = std.testing.expect;\n\nfn read(x: u8) !void {\n" ++
        "    try expect(x > 0);\n    try expect(x < 9);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a formatting method of a trait owes no assertion" {
    const implemented = "impl fmt::Display for Error {\n    fn fmt(&self, formatter: &mut " ++
        "fmt::Formatter<'_>) -> fmt::Result {\n        let text = " ++
        "\"error\";\n\n        formatter.write_str(text)\n    }\n}\n";

    const free = "fn fmt(value: u32) -> u32 {\n    let doubled = value * 2;\n\n    " ++
        "doubled\n}\n";

    try testing.expect_quiet(@This(), .rust, implemented);
    try expect_one(.rust, free, null);
}

test "a run of macro bangs does not outcount the tree" {
    try expect_one(.rust, "fn f() {\n    a!b!c!d!e!f!g!h!i!j!k!l!m!\n}\n", null);
}

test "a long function without assertions is reported" {
    const gpa = std.testing.allocator;
    const source = try repeated(gpa, "fn wide() {\n");
    defer gpa.free(source);

    try expect_one(.rust, source, "0 assertions");
}

test "a function with two assertions is quiet" {
    const gpa = std.testing.allocator;
    const source = try repeated(gpa, "fn wide() {\n    assert!(a);\n    assert!(b);\n");
    defer gpa.free(source);

    try testing.expect_quiet(@This(), .rust, source);
}

test "the density counts the whole file once" {
    const source = "fn first() {\n    let a = 1;\n    let b = 2;\n    let c = 3;\n}\n\n" ++
        "fn second() {\n    let d = 1;\n    let e = 2;\n    let f = 3;\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "across 2 functions") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(0), "under the 4") != null);
}

test "a function of one statement joins the denominator" {
    try expect_one(.rust, "fn narrow() {\n    work(1);\n}\n", "across 1 function");
}

test "a function with an empty body stays out of the denominator" {
    try testing.expect_quiet(@This(), .rust, "fn narrow() {\n}\n");
}

test "every function joins the denominator" {
    const source = "def narrow(value):\n    assert value > 0\n    assert value < 9\n\n" ++
        "def wide():\n    a = 1\n    b = 2\n    c = 3\n";

    try expect_one(.python, source, "across 2 functions");
}

test "a trivially true assertion does not count" {
    const source = "fn narrow() {\n    assert!(true);\n    assert!(a == a);\n    work(1);\n}\n";

    try expect_one(.rust, source, "0 assertions");
}

test "a comparison whose first value is a literal counts" {
    const rust = "fn narrow() {\n    assert_eq!(1, padding(11));\n    assert_ne!(true, " ++
        "done());\n    work(1);\n}\n";

    const zig = "fn narrow() !void {\n    try std.testing.expectEqual(1, padding(11));\n    " ++
        "try std.testing.expectEqual(true, done());\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .zig, zig);
}

test "a python definition named like an assertion does not count" {
    try expect_one(.python, "def assert_valid(value):\n    work(value)\n", "0 assertions");
}

test "a go panic under a bare if is an assertion" {
    const source = "package main\n\nfunc scale(value int) int {\n\tif value < 0 {\n\t\t" ++
        "panic(\"negative\")\n\t}\n\tif value > 9 {\n\t\tpanic(\"wide\")\n\t}\n\t" ++
        "return value * 2\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a go panic under an if with an else is not an assertion" {
    const source = "package main\n\nfunc scale(value int) int {\n\tif value < 0 {\n\t\t" ++
        "panic(\"negative\")\n\t} else {\n\t\treturn 0\n\t}\n\treturn value * 2\n}\n";

    try expect_one(.go, source, "0 assertions");
}

test "a rust panic under a bare if is an assertion" {
    const source = "fn scale(value: i32) -> i32 {\n    if value < 0 {\n" ++
        "        panic!(\"negative\");\n    }\n    if value > 9 {\n" ++
        "        panic!(\"wide\");\n    }\n    value * 2\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a method of a value named panic is not a panic" {
    const source = "fn release(handle: Handle) {\n    let panic = catch(handle);\n" ++
        "    if panic.is_err() {\n        work(1);\n    }\n}\n";

    try expect_one(.rust, source, "0 assertions");
}

test "a test function counts like any other" {
    try expect_one(.rust, "fn test_narrow() {\n    work(1);\n}\n", null);
}

test "a rust macro statement counts twice" {
    const source = "fn narrow() {\n    println!(\"one\");\n    let value = 1;\n}\n";

    try expect_one(.rust, source, "across 1 function");
}

test "an item a body declares is a statement" {
    const source = "fn root() {\n    fn inner() {}\n}\n\nfn other() {\n    struct Local;\n}\n\n" ++
        "fn third() {\n    impl Local {}\n}\n\nfn tail() -> u32 {\n    value\n}\n";

    try expect_one(.rust, source, "across 4 functions");
}

test "a python with is a statement" {
    const source = "def first(self):\n    with lock:\n        self.assertTrue(ready)\n\n\n" ++
        "def second(self):\n    value = 1\n";

    try expect_one(.python, source, "across 2 functions");
}

test "a python async with is a statement" {
    const source = "async def a(x):\n    async with x as y:\n        y.go()\n\n\n" ++
        "async def b(x):\n    \"\"\"Open the session.\"\"\"\n    async with x as y:\n" ++
        "        y.go()\n";

    try expect_one(.python, source, "carries 0 assertions across 2 functions");
}

test "a rust tail expression joins the denominator" {
    try expect_one(.rust, "fn narrow() -> u32 {\n    value\n}\n", "across 1 function");
}

test "a zig panic guard counts with or without braces" {
    const unbraced = "fn scale(x: u32) u32 {\n    if (x == 0) @panic(\"zero\");\n\n" ++
        "    return x;\n}\n";

    try expect_one(.zig, unbraced, "carries 1 assertion");
}

test "a panic on an else arm or a switch prong is not an assertion" {
    const emptied = "fn scale(x: u32) u32 {\n    if (x == 0) @panic(\"zero\") else {}\n\n" ++
        "    return x;\n}\n";

    const chained = "fn scale(x: u32) u32 {\n    if (x == 0) {\n        return 0;\n" ++
        "    } else if (x > 9) {\n        @panic(\"wide\");\n    }\n\n    return x;\n}\n";

    const pronged = "fn scale(x: u32) u32 {\n    switch (x) {\n        0 => {\n" ++
        "            @panic(\"zero\");\n        },\n        else => {},\n    }\n\n" ++
        "    return x;\n}\n";

    try expect_one(.zig, emptied, "carries 0 assertions");
    try expect_one(.zig, chained, "carries 0 assertions");
    try expect_one(.zig, pronged, "carries 0 assertions");
}

test "a qualified library panic under a bare if is an assertion" {
    const formatted = "const std = @import(\"std\");\n\nfn scale(x: u32) u32 {\n" ++
        "    if (x == 0) {\n        std.debug.panic(\"zero {d}\", .{x});\n    }\n\n" ++
        "    return x;\n}\n";

    const aliased = "const std = @import(\"std\");\nconst debug = std.debug;\n\n" ++
        "fn scale(x: u32) u32 {\n    if (x == 0) debug.panic(\"zero {d}\", .{x});\n\n" ++
        "    return x;\n}\n";

    const method = "const Handle = struct {\n" ++
        "    fn panic(handle: Handle, text: []const u8) void {\n        _ = handle;\n" ++
        "        _ = text;\n    }\n};\n\nfn scale(handle: Handle, x: u32) u32 {\n" ++
        "    if (x == 0) handle.panic(\"zero\");\n\n    return x;\n}\n";

    const rust_paths = "fn scale(value: i32) -> i32 {\n    if value < 0 {\n" ++
        "        std::panic!(\"negative\");\n    }\n    if value > 9 {\n" ++
        "        core::panic!(\"wide\");\n    }\n    value * 2\n}\n";

    try expect_one(.zig, formatted, "carries 1 assertion");
    try expect_one(.zig, aliased, "carries 1 assertion");
    try expect_one(.zig, method, "carries 0 assertions across 2 functions");
    try testing.expect_quiet(@This(), .rust, rust_paths);
}

test "a rust panic guard counts without a semicolon" {
    const tail = "pub fn scale(value: i32) -> i32 {\n    if value < 0 {\n        panic!()\n" ++
        "    }\n\n    value * 2\n}\n";

    const qualified = "pub fn scale(value: i32) -> i32 {\n    if value == 0 {\n" ++
        "        std::panic!(\"zero\")\n    }\n\n    value * 2\n}\n";

    const nested = "pub fn remove(directory: bool, value: Result<u32, u32>) {\n" ++
        "    if directory {\n        if let Err(error) = value {\n" ++
        "            panic!(\"failed {error}\")\n        }\n" ++
        "    } else if let Err(error) = value {\n        panic!(\"failed {error}\")\n    }\n}\n";

    try expect_one(.rust, tail, "carries 1 assertion across 1 function");
    try expect_one(.rust, qualified, "carries 1 assertion across 1 function");
    try expect_one(.rust, nested, "carries 1 assertion across 1 function");
}

test "a panic in a rust match arm is not an assertion" {
    const braced = "pub fn pick(value: Result<u32, u32>) -> u32 {\n    match value {\n" ++
        "        Ok(found) => found,\n        Err(_) => {\n            panic!(\"missing\");\n" ++
        "        }\n    }\n}\n";

    const unbraced = "pub fn pick(value: Result<u32, u32>) -> u32 {\n    match value {\n" ++
        "        Ok(found) => found,\n        Err(_) => panic!(\"missing\"),\n    }\n}\n";

    try expect_one(.rust, braced, "carries 0 assertions across 1 function");
    try expect_one(.rust, unbraced, "carries 0 assertions across 1 function");
}

test "a python raise guard is an assertion" {
    const guarded = "from django import forms\n" ++
        "from django.core.exceptions import PermissionDenied, ValidationError\n\n\n" ++
        "class NameForm(forms.Form):\n    def clean_name(self):\n" ++
        "        name = self.cleaned_data['name']\n        if not name.strip():\n" ++
        "            raise ValidationError('The name is blank.')\n        if len(name) > 80:\n" ++
        "            raise ValidationError('The name is long.')\n        return name\n\n\n" ++
        "def view(request):\n    if not request.user.is_authenticated:\n" ++
        "        raise PermissionDenied\n    if request.method != 'GET':\n" ++
        "        message = f'bad method {request.method}'\n" ++
        "        raise PermissionDenied(message)\n    return None\n\n\ndef other(x):\n" ++
        "    return x\n";

    const handled = "def view(request, user):\n    if user is not None:\n" ++
        "        if not user.is_active:\n            raise PermissionError('inactive')\n" ++
        "    if request is None:\n        raise ValueError('request')\n    else:\n" ++
        "        request.close()\n    if user is None:\n        request.log('anonymous')\n" ++
        "        raise PermissionError('anonymous')\n    return user\n";

    try expect_one(.python, guarded, "carries 4 assertions across 3 functions");
    try expect_one(.python, handled, "carries 1 assertion across 1 function");
}

test "a python assertion that cannot fail does not count" {
    const trivial = "def check(x):\n    assert x is x\n    assert (x, 'message')\n" ++
        "    assert 'text'\n    assert not False\n    assert [x]\n    assert {x: 1}\n";

    const checking = "def check(x):\n    assert x is not None\n    assert (x)\n" ++
        "    assert [y for y in x]\n    assert f'{x}'\n    assert ''\n    assert (*x,)\n\n\n" ++
        "def first(x):\n    return x\n\n\ndef second(x):\n    return x\n\n\ndef third(x):\n" ++
        "    return x\n";

    try expect_one(.python, trivial, "carries 0 assertions across 1 function");
    try expect_one(.python, checking, "carries 6 assertions across 4 functions");
}

test "a self comparison that can run code of its own counts" {
    const dispatched = "class Holder:\n    @property\n    def flags(self):\n" ++
        "        return object()\n\n\ndef make():\n    return object()\n\n\ndef bare(x):\n" ++
        "    assert x is x\n\n\ndef member(obj):\n    assert obj.flags is obj.flags\n\n\n" ++
        "def subscript(items):\n    assert items[0] is items[0]\n\n\ndef bound_identity():\n" ++
        "    made = make()\n    assert made is made\n\n\ndef bound_equality():\n" ++
        "    made = make()\n    assert made == made\n\n\ndef parameter_equality(x: int):\n" ++
        "    assert x == x\n";

    const implemented = "class Reading:\n    def __init__(self, value):\n" ++
        "        self.value = value\n\n    def __eq__(self, other):\n" ++
        "        return self.value == other.value\n\n\ndef check(reading):\n" ++
        "    assert reading == reading\n";

    const rust = "pub struct Ordered(pub f32);\n\nimpl PartialEq for Ordered {\n" ++
        "    fn eq(&self, other: &Self) -> bool {\n" ++
        "        self.0.to_bits() == other.0.to_bits()\n    }\n}\n\n" ++
        "pub fn check(value: Ordered) {\n    assert!(value == value);\n}\n";

    try expect_one(.python, dispatched, "carries 3 assertions across 8 functions");
    try expect_one(.python, implemented, "carries 1 assertion across 3 functions");
    try expect_one(.rust, rust, "carries 1 assertion across 2 functions");
}

test "an identity comparison does not count in a file that implements a comparison" {
    const source = "class Reading:\n    def __eq__(self, other):\n        return False\n\n\n" ++
        "def check(self, x):\n    assert x is x\n    assert x is not x\n" ++
        "    self.assertIs(x, x)\n    assert x == x\n    self.assertIsNone(x, x)\n";

    try expect_one(.python, source, "carries 2 assertions across 2 functions");
}

test "a python assertion of a generator expression does not count" {
    const source = "def check(items):\n    assert (x for x in items)\n" ++
        "    assert (x for x, y in items), \"m\"\n    assert [x for x in items]\n" ++
        "    assert {x for x in items}\n\n\ndef first(items):\n    return items[0]\n";

    try expect_one(.python, source, "carries 2 assertions across 2 functions");
}

test "a helper that compares a term with itself does not count" {
    const python = "import unittest\n\n\nclass Checks(unittest.TestCase):\n" ++
        "    def test_equal(self):\n        value = 1\n        self.assertEqual(value, value)\n" ++
        "\n    def test_identity(self):\n        value = 1\n" ++
        "        self.assertIs(value, value)\n\n    def test_real(self):\n        value = 1\n" ++
        "        self.assertEqual(value, 1)\n";

    const rust = "pub fn same(a: u32) -> u32 {\n    assert_eq!(a, a);\n    a\n}\n\n" ++
        "pub fn real(a: u32) -> u32 {\n    assert_eq!(a, 1);\n    a\n}\n";

    try expect_one(.python, python, "carries 1 assertion across 3 functions");
    try expect_one(.rust, rust, "carries 1 assertion across 2 functions");
}

test "a python stub body stays out of the denominator" {
    const stubbed = "from typing import Protocol, overload\n\n\nclass Reader(Protocol):\n" ++
        "    def read(self, n: int) -> bytes: ...\n\n    def close(self) -> None:\n" ++
        "        \"\"\"Close the reader.\"\"\"\n        ...\n\n\n@overload\n" ++
        "def parse(text: str) -> int: ...\n@overload\ndef parse(text: bytes) -> int: ...\n" ++
        "def parse(text):\n    \"\"\"Parse the text.\"\"\"\n    return len(text)\n\n\n" ++
        "def idle():\n    pass\n";

    try expect_one(.python, stubbed, "carries 0 assertions across 1 function");
}

test "a comment after an assertion leaves the density as it was" {
    const header = "import unittest\n\n\nclass Chunks(unittest.TestCase):\n" ++
        "    def test_consumed(self):\n        chunks = []\n";

    const assertion = "        self.assertEqual(len(chunks), 0)";
    const plain = header ++ assertion ++ "\n";
    const commented = header ++ assertion ++ "  # All chunks were consumed.\n";
    var expected = try testing.analyze(@This(), .python, plain);
    defer expected.deinit();

    var found = try testing.analyze(@This(), .python, commented);
    defer found.deinit();

    try std.testing.expectEqual(expected.count(), found.count());

    for (0..found.count()) |index| {
        const held: u32 = @intCast(index);

        try std.testing.expectEqualStrings(expected.message(held), found.message(held));
    }
}

test "a helper called inside another call counts the same on one line or two" {
    const header = "from numpy.testing import assert_raises, assert_string_equal\n\n\n" ++
        "def check():\n";

    const joined = header ++
        "    assert_raises(AssertionError, lambda: assert_string_equal(\"aaa\", \"a+b\"))\n";

    const split = header ++ "    assert_raises(AssertionError,\n" ++
        "                  lambda: assert_string_equal(\"aaa\", \"a+b\"))\n";

    var expected = try testing.analyze(@This(), .python, joined);
    defer expected.deinit();

    var found = try testing.analyze(@This(), .python, split);
    defer found.deinit();

    try std.testing.expectEqual(expected.count(), found.count());

    for (0..found.count()) |index| {
        const held: u32 = @intCast(index);

        try std.testing.expectEqualStrings(expected.message(held), found.message(held));
    }
}

test "a zig method named expect or assert on another value is not an assertion" {
    const source = "const Parser = struct {\n" ++
        "    fn expect(parser: *Parser, kind: u8) void {\n" ++
        "        _ = parser;\n        _ = kind;\n    }\n" ++
        "    fn assert(parser: *Parser, ok: bool) void {\n" ++
        "        _ = parser;\n        _ = ok;\n    }\n};\n\n" ++
        "fn parse(parser: *Parser) void {\n" ++
        "    parser.expect(1);\n    parser.assert(true);\n}\n";

    try expect_one(.zig, source, "carries 0 assertions across 3 functions");
}

test "a zig alias reusing an expectation name or using pub const or a testing alias counts" {
    const renamed = "const std = @import(\"std\");\n" ++
        "const expect = std.testing.expectEqual;\n\n" ++
        "fn check(next: u32) !void {\n    try expect(2, next);\n    try expect(1, next);\n" ++
        "    try expect(next, next);\n}\n\nfn empty_other(x: u32) u32 {\n    return x;\n}\n";

    const public_and_chained = "const std = @import(\"std\");\n" ++
        "const t = std.testing;\n" ++
        "pub const expect = t.expect;\n\n" ++
        "fn check(x: u32) !void {\n    try expect(x > 0);\n    try expect(x < 9);\n}\n";

    try expect_one(.zig, renamed, "carries 2 assertions across 2 functions");
    try testing.expect_quiet(@This(), .zig, public_and_chained);
}

test "a helper whose first argument is not a condition counts with 1 or True" {
    const python = "class Checks:\n" ++
        "    def test_counts(self, mock, rows, value, page):\n" ++
        "        with self.assertNumQueries(1):\n            mock.assert_called_with(True)\n" ++
        "        self.assertIs(True, value)\n        self.assertIn(1, rows)\n" ++
        "        page.assert_row(1, \"Total\")\n        self.assertTrue(True)\n\n" ++
        "    def other_one(self):\n        return 1\n\n" ++
        "    def other_two(self):\n        return 2\n\n" ++
        "    def other_three(self):\n        return 3\n";

    const zig = "const std = @import(\"std\");\n\nfn check(scale: f64) !void {\n" ++
        "    try std.testing.expectApproxEqAbs(1, scale, 0.001);\n" ++
        "    try std.testing.expect(true);\n}\n";

    try expect_one(.python, python, "carries 5 assertions across 4 functions");
    try expect_one(.zig, zig, "carries 1 assertion across 1 function");
}

test "pytest raises, warns, and fail count as assertions" {
    const direct = "import pytest\n\ndef test_errors():\n" ++
        "    with pytest.raises(ValueError):\n        load(\"\")\n" ++
        "    with pytest.warns(UserWarning):\n        load(\"old\")\n" ++
        "    pytest.fail(\"reached\")\n\n" ++
        "def other():\n    return 1\n";

    const aliased = "import pytest as pt\nfrom pytest import raises, warns as check_warns\n\n" ++
        "def test_errors():\n    with pt.raises(ValueError):\n        load(\"\")\n" ++
        "    with raises(KeyError):\n        load(\"k\")\n" ++
        "    with check_warns(UserWarning):\n        load(\"w\")\n" ++
        "    obj.raises(ValueError)\n\ndef raises():\n    return 1\n\n" ++
        "def other():\n    return 2\n";

    try expect_one(.python, direct, "carries 3 assertions across 2 functions");
    try expect_one(.python, aliased, "carries 3 assertions across 3 functions");
}

test "a zig function whose body is a comptime or bare block joins the denominator" {
    const comptime_body = "fn size_of(comptime T: type) u32 {\n" ++
        "    comptime {\n        return @sizeOf(T);\n    }\n}\n";

    const labelled_body = "fn step() void {\n" ++
        "    blk: {\n        break :blk;\n    }\n    unreachable;\n}\n";

    const empty_body = "fn empty() void {}\n";

    try expect_one(.zig, comptime_body, "carries 0 assertions across 1 function");
    try expect_one(.zig, labelled_body, "carries 1 assertion across 1 function");
    try testing.expect_quiet(@This(), .zig, empty_body);
}

test "a zig container-level comptime block counts toward file assertion density" {
    const top_level = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const block_size: u32 = 4096;\nconst sector_size: u32 = 512;\n\n" ++
        "comptime {\n    assert(block_size % sector_size == 0);\n" ++
        "    assert(block_size >= sector_size);\n}\n\n" ++
        "fn read(x: u32) u32 {\n    return x;\n}\n";

    const inside_struct = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "const Header = extern struct {\n    size: u32,\n\n" ++
        "    comptime {\n        assert(@sizeOf(Header) == 4);\n" ++
        "        assert(@alignOf(Header) == 4);\n    }\n};\n\n" ++
        "fn read(h: Header) u32 {\n    return h.size;\n}\n";

    const trivial_only = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "comptime {\n    assert(true);\n}\n\n" ++
        "fn read(x: u32) u32 {\n    return x;\n}\n";

    try testing.expect_quiet(@This(), .zig, top_level);
    try testing.expect_quiet(@This(), .zig, inside_struct);
    try expect_one(.zig, trivial_only, "carries 0 assertions across 1 function");
}

test "a zig function whose only statement is unreachable joins the denominator" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn stub() !void {\n    unreachable;\n}\n\n" ++
        "fn pad(x: u32) void {\n    std.debug." ++ "assert(x == 0);\n}\n";

    try expect_one(.zig, source, "carries 2 assertions across 2 functions");
}

test "javascript block-bodied arrows join the denominator and carry assertions" {
    const quiet = "function half(value) {\n    return value / 2;\n}\n\n" ++
        "const square = (value) => {\n    assert(value >= 0);\n" ++
        "    assert(Number.isFinite(value));\n    assert(half(value) >= 0);\n" ++
        "    assert(Number.isFinite(half(value)));\n    return value * value;\n};\n";

    const short = "function square(value) {\n    assert(value >= 0);\n" ++
        "    assert(Number.isFinite(value));\n    return value * value;\n}\n\n" ++
        "const half = (value) => {\n    return value / 2;\n};\n";

    const expression_arrow = "function square(value) {\n    assert(value >= 0);\n" ++
        "    assert(Number.isFinite(value));\n    return value * value;\n}\n\n" ++
        "const double = (value) => value * 2;\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try expect_one(.javascript, short, "carries 2 assertions across 2 functions");
    try testing.expect_quiet(@This(), .javascript, expression_arrow);
}

test "javascript unlisted helper calls and method definitions do not count as assertions" {
    const unlisted = "function parse(parser) {\n    parser.expect(\")\");\n" ++
        "    assertValidHeaders(parser.headers);\n    assert.expect(2);\n" ++
        "    return parser.value;\n}\n";

    const definitions = "interface Protocol {\n" ++
        "    assertRegistered(names: string[]): void;\n}\n\n" ++
        "class Checker {\n    expectOne(url: string) {\n        return url;\n    }\n}\n";

    const generator = "function* assertGen(x) {\n    yield x;\n    yield x + 1;\n}\n";

    try expect_one(.javascript, unlisted, "carries 0 assertions across 1 function");
    try expect_one(.typescript, definitions, "carries 0 assertions across 1 function");
    try expect_one(.javascript, generator, "carries 0 assertions across 1 function");
}

test "a javascript function whose body is one labelled loop joins the denominator" {
    const source = "function drain(queue) {\n    outer: while (queue.length > 0) {\n" ++
        "        queue.pop();\n        continue outer;\n    }\n}\n\n" ++
        "function first(queue) {\n    assert(queue.length > 0);\n" ++
        "    assert(Array.isArray(queue));\n    return queue[0];\n}\n";

    try expect_one(.javascript, source, "carries 2 assertions across 2 functions");
}

test "python __str__ and __repr__ taking only self stay out of the denominator" {
    const formatted = "class ApiError(Exception):\n    def __init__(self, code, message):\n" ++
        "        if code <= 0:\n            raise ValueError('bad code')\n" ++
        "        if not message:\n            raise ValueError('blank')\n" ++
        "        self.code = code\n        self.message = message\n\n" ++
        "    def __str__(self):\n        return f'{self.code}: {self.message}'\n\n" ++
        "    def __repr__(self):\n        return f'ApiError({self.code!r})'\n";

    const extra_argument = "class ApiError(Exception):\n    def __str__(self, style):\n" ++
        "        return style\n";

    const free_fn = "def __str__(self):\n    return 'x'\n";

    try testing.expect_quiet(@This(), .python, formatted);
    try expect_one(.python, extra_argument, "carries 0 assertions across 1 function");
    try expect_one(.python, free_fn, "carries 0 assertions across 1 function");
}

test "go testify assert.New builds an instance rather than counting as an assertion" {
    const instance_only =
        \\package demo
        \\
        \\func TestOnlyNew(t *testing.T) {
        \\    a := assert.New(t)
        \\    _ = a
        \\}
        \\
    ;

    const instance_checks =
        \\package demo
        \\
        \\func TestChecks(t *testing.T, err error, got int) {
        \\    a := assert.New(t)
        \\    r := require.New(t)
        \\    a.NoError(err)
        \\    r.Equal(1, got)
        \\}
        \\
    ;

    const suite_checks =
        \\package demo
        \\
        \\type MySuite struct {
        \\    suite.Suite
        \\}
        \\
        \\func (s *MySuite) TestSuite(err error, ok bool) {
        \\    s.NoError(err)
        \\    s.Require().NoError(err)
        \\    s.Assert().True(ok)
        \\    s.Run("sub", func() {
        \\        s.True(ok)
        \\    })
        \\}
        \\
    ;

    const suite_non_asserts =
        \\package demo
        \\
        \\type MySuite struct {
        \\    suite.Suite
        \\}
        \\
        \\func (s *MySuite) TestNoAsserts() {
        \\    s.Run("sub", func() {})
        \\    _ = s.T()
        \\}
        \\
    ;

    try expect_one(.go, instance_only, "carries 0 assertions across 1 function");
    try testing.expect_quiet(@This(), .go, instance_checks);
    try testing.expect_quiet(@This(), .go, suite_checks);
    try expect_one(.go, suite_non_asserts, "carries 0 assertions across 1 function");
}

test "assertions proven unable to fail by TS049 do not count toward TS004" {
    const zig = "fn f(x: u32) u32 {\n    assert(2 > 1);\n    assert(!false);\n" ++
        "    assert(x > 0 or true);\n    assert(x >= 0);\n    assert(comptime true);\n" ++
        "    return x;\n}\n";

    const python = "def f(self, x):\n    assert 2\n    assert 2 > 1\n    assert f'text {x}'\n" ++
        "    assert ...\n    assert len(x) >= 0\n    self.assertFalse(False)\n    return x\n";

    const rust = "fn f(x: u32, ready: bool) {\n" ++
        "    assert!(2 > 1);\n    assert!(!false);\n    assert!(x >= 0);\n" ++
        "    assert!(ready || true);\n    assert_ne!(1, 2);\n    assert!(false);\n}\n";

    const source_typescript = "declare function assert<T>(v: T): asserts v;\n\n" ++
        "function f(x: number) {\n    assert<boolean>(true);\n    assert(1 === 1);\n" ++
        "    expect(true).toBeTruthy();\n    assert<boolean>(x > 0);\n}\n";

    const go = "package main\n\nfunc f(x int) int {\n\tassert(2 > 1)\n\treturn x\n}\n";
    const odin = "package main\n\nf :: proc(x: int) -> int {\n\tassert(2 > 1)\n\treturn x\n}\n";

    try expect_one(.zig, zig, "carries 0 assertions across 1 function");
    try expect_one(.python, python, "carries 0 assertions across 1 function");
    try expect_one(.rust, rust, "carries 1 assertion across 1 function");
    try expect_one(.typescript, source_typescript, "carries 1 assertion across 1 function");
    try expect_one(.go, go, "carries 0 assertions across 1 function");
    try expect_one(.odin, odin, "carries 0 assertions across 1 function");
}

test "rust functions whose body is a single tail expression count" {
    const source =
        \\struct P { x: u32 }
        \\
        \\fn add(x: u32) -> u32 { x + 1 }
        \\fn count(v: &[u8]) -> usize { v.len() }
        \\fn id(x: u32) -> u32 { x }
        \\fn build(x: u32) -> P { P { x } }
        \\fn make() -> impl Fn() -> u32 { || 1 }
        \\fn fut() -> impl Future<Output = u32> { async { 1 } }
        \\fn raw() -> u32 { unsafe { g() } }
        \\
    ;

    try expect_one(.rust, source, "carries 0 assertions across 7 functions");
}

test "odin directives, formatted assertions, unreachable, and testing helpers count" {
    const source =
        \\package demo
        \\
        \\import t "core:testing"
        \\
        \\#assert(size_of(u64) == 8)
        \\
        \\check :: proc(ctx: ^t.T, ok: bool, a: int, b: int) {
        \\    assertf(ok, "bad")
        \\    ensuref(ok, "bad")
        \\    assert_contextless(ok)
        \\    ensure_contextless(ok)
        \\    t.expect(ctx, ok)
        \\    t.expectf(ctx, ok, "bad")
        \\    t.expect_value(ctx, a, b)
        \\    unreachable()
        \\}
        \\
        \\other :: proc(x: int) -> int { return x + 1 }
        \\
    ;

    try testing.expect_quiet(@This(), .odin, source);
}

test "go testing fatal and error guards count only inside an if without else" {
    const guarded =
        \\package demo
        \\
        \\import tst "testing"
        \\
        \\func TestChecks(t *tst.T, err error, got int, want int) {
        \\    if err != nil {
        \\        t.Fatalf("err: %v", err)
        \\    }
        \\    if got != want {
        \\        t.Errorf("got %d want %d", got, want)
        \\    }
        \\}
        \\
        \\func TestSub(t *tst.T, ok bool) {
        \\    t.Run("sub", func(t *tst.T) {
        \\        if !ok {
        \\            t.FailNow()
        \\        }
        \\        if !ok {
        \\            t.Error("bad")
        \\        }
        \\    })
        \\}
        \\
    ;

    const unguarded =
        \\package demo
        \\
        \\import "testing"
        \\
        \\func TestBad(t *testing.T, u Logger, ok bool) {
        \\    t.Fatal("always")
        \\    if ok {
        \\        t.Log("ok")
        \\    } else {
        \\        t.Error("else")
        \\    }
        \\    if !ok {
        \\        u.Error("not testing")
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .go, guarded);
    try expect_one(.go, unguarded, "carries 0 assertions across 1 function");
}

test "zig compileError guard counts as an assertion" {
    const guarded = "fn check(comptime T: type) void {\n" ++
        "    if (@sizeOf(T) == 0) @compileError(\"zero\");\n" ++
        "    if (@alignOf(T) == 0) @compileError(\"align\");\n}\n";

    const unguarded = "fn check(comptime flag: bool) void {\n" ++
        "    @compileError(\"always\");\n" ++
        "    if (flag) {} else { @compileError(\"else\"); }\n}\n";

    try testing.expect_quiet(@This(), .zig, guarded);
    try expect_one(.zig, unguarded, "carries 0 assertions across 1 function");
}

test "python raise NotImplementedError stubs and data-model raise guards behave cleanly" {
    const stubs =
        \\class Base:
        \\    def a(self):
        \\        raise NotImplementedError
        \\
        \\    def b(self):
        \\        "doc"
        \\        raise NotImplementedError("implement me")
        \\
    ;

    const non_stub =
        \\def bad(x):
        \\    y = x + 1
        \\    raise NotImplementedError(str(y))
        \\
    ;

    const string_guard =
        \\class Item:
        \\    def __str__(self):
        \\        if not self.name:
        \\            raise ValueError("missing")
        \\        return self.name
        \\
        \\    def work(self):
        \\        return self.name.strip()
        \\
    ;

    try testing.expect_quiet(@This(), .python, stubs);
    try expect_one(.python, non_stub, "carries 0 assertions across 1 function");
    try expect_one(.python, string_guard, "carries 0 assertions across 1 function");
}

test "go and odin package-level function literals count as functions" {
    const go =
        \\package demo
        \\
        \\var handler = func(x int) int { return x + 1 }
        \\var empty = func() {}
        \\
    ;

    const odin =
        \\package demo
        \\
        \\handler := proc(x: int) -> int { return x + 1 }
        \\empty := proc() {}
        \\
    ;

    try expect_one(.go, go, "carries 0 assertions across 1 function");
    try expect_one(.odin, odin, "carries 0 assertions across 1 function");
}

test "TIGER-1345 every package-level function literal of a value list counts" {
    const go =
        \\package demo
        \\
        \\var first, second = func(x int) int {
        \\    if x < 0 { panic("first") }
        \\    return x
        \\}, func(x int) int {
        \\    if x < 0 { panic("second") }
        \\    return x
        \\}
        \\
        \\var count, third = 3, func(x int) int { return x }
        \\
        \\var (
        \\    fourth, fifth = 5, func(x int) int { return x }
        \\)
        \\
    ;

    const odin =
        \\package demo
        \\
        \\first, second := proc(x: int) -> int {
        \\    assert(x > 0)
        \\    return x
        \\}, proc(x: int) -> int {
        \\    assert(x > 1)
        \\    return x
        \\}
        \\
        \\count, third := 3, proc(x: int) -> int { return x }
        \\
    ;

    try expect_one(.go, go, "carries 2 assertions across 4 functions");
    try expect_one(.odin, odin, "carries 2 assertions across 3 functions");
}

test "rust module-level and impl-level const assertions count" {
    const counted =
        \\const _: () = assert!(std::mem::size_of::<u64>() == 8);
        \\const _: () = assert!(std::mem::align_of::<u64>() >= 4);
        \\
        \\struct S;
        \\
        \\impl S {
        \\    const _CHECK: () = assert!(std::mem::size_of::<S>() == 0);
        \\    const _PAIR: () = assert!(std::mem::align_of::<S>() == 1);
        \\}
        \\
        \\fn first(x: u32) -> u32 { x + 1 }
        \\fn second(x: u32) -> u32 { x + 2 }
        \\
    ;

    const trivial_const =
        \\const _: () = assert!(true);
        \\
        \\fn first(x: u32) -> u32 { x + 1 }
        \\
    ;

    try testing.expect_quiet(@This(), .rust, counted);
    try expect_one(.rust, trivial_const, "carries 0 assertions across 1 function");
}

test "javascript imported node assert functions count toward TS004" {
    const source =
        \\import { ok, strictEqual } from 'node:assert';
        \\import check from 'node:assert/strict';
        \\import * as asserts from 'node:assert';
        \\
        \\function run(a, b, list) {
        \\    ok(list.pop());
        \\    strictEqual(a && b, true);
        \\    check(a && b);
        \\    asserts.ok(list.pop());
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, source);
}

test "zig assertions in a container initializer count toward the file" {
    const cases = [_]struct { message: []const u8, source: []const u8 }{
        .{
            .message = "carries 1 assertion across 1 function",
            .source =
            \\const node_size = 16 * 1024;
            \\const table_size = blk: {
            \\    const size = 4 * node_size;
            \\    assert(size % node_size == 0);
            \\    break :blk size;
            \\};
            \\fn half() u32 {
            \\    return table_size / 2;
            \\}
            ,
        },
        .{
            .message = "carries 1 assertion across 1 function",
            .source =
            \\const Layout = struct {
            \\    const table_size = blk: {
            \\        assert(node_size > 0);
            \\        break :blk node_size;
            \\    };
            \\    fn half() u32 {
            \\        return table_size / 2;
            \\    }
            \\};
            ,
        },
        .{
            .message = "carries 2 assertions across 2 functions",
            .source =
            \\fn Ring(comptime size: u32) type {
            \\    return struct {
            \\        comptime {
            \\            assert(size > 0);
            \\            assert(size % 2 == 0);
            \\        }
            \\    };
            \\}
            \\fn half() u32 {
            \\    return 2;
            \\}
            ,
        },
    };

    for (cases) |case| {
        var findings = try testing.analyze(@This(), .zig, case.source);
        defer findings.deinit();

        try std.testing.expectEqual(1, findings.count());
        try std.testing.expect(std.mem.find(u8, findings.message(0), case.message) != null);
    }
}
