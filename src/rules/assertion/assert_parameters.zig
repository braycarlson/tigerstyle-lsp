const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const rust_types = @import("../rust_types.zig");
const support = @import("../support.zig");
const test_scope = @import("../test_scope.zig");
const testing = @import("../testing.zig");
const trivial_assert = @import("../control.zig").trivial_assert;
const Context = @import("../context.zig");
const Domains = @import("parameter_domains.zig");
const closed_types = @import("closed_types.zig");
const js_parameters = @import("assert_parameters_javascript.zig");
const language_parameters = @import("assert_parameters_languages.zig");
const remote_domains = @import("remote_domains.zig");
const Children = scylla.View.Children;
const Function = scylla.View.Function;
const Language = scylla.Language;
const Nodes = @import("../../linter.zig").NamedNodes.Nodes;
const Parameter = scylla.View.Parameter;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const TypeMemo = @import("../type_memo.zig");
const View = scylla.View;
const parameter_count_max = scylla.limits.parameter_count_max;

const Entry = struct {
    children: ?Children,
    count: u32,
    kinds: [entry_count_max]Kind,
    opening: bool,
    state: State,
    statements: [entry_count_max]View,

    const Kind = enum {
        assertion,
        declaration,
        discard,
        effect,
        guard,
    };

    const State = enum {
        ended,
        open,
        overflowed,
    };

    fn begin(entry: *Entry, body: ?View) void {
        if (body) |block| assert(block.parent() != null);

        entry.children = if (body) |block| block.children() else null;
        entry.count = 0;
        entry.opening = true;
        entry.state = if (body == null) .ended else .open;

        assert(entry.count == 0);
        assert((entry.state == .open) == (entry.children != null));
    }

    fn extend(entry: *Entry, context: *const Context) bool {
        assert(entry.state == .open);
        assert(entry.children != null);

        const children = &entry.children.?;

        for (0..children.remaining) |_| {
            const statement = children.next() orelse break;

            if (entry.opening) {
                if (js_parameters.is_javascript(context)) {
                    if (js_parameters.is_directive(context, statement)) continue;

                    entry.opening = false;
                } else {
                    entry.opening = false;

                    if (is_docstring(context, statement)) continue;
                }
            }

            const kind = entry_kind(context, statement) orelse break;

            if (entry.count == entry_count_max) {
                entry.state = .overflowed;

                return false;
            }

            entry.kinds[entry.count] = kind;
            entry.statements[entry.count] = statement;
            entry.count += 1;

            return true;
        }

        entry.state = .ended;

        return false;
    }

    fn asserts(
        entry: *Entry,
        context: *const Context,
        file_index: *const FileIndex,
        function: Function,
        trivial_memo: *trivial_assert.Memo,
        name: []const u8,
    ) ?bool {
        var aliases: [typeof_alias_max][]const u8 = undefined;
        var alias_count: u32 = 0;
        var position: u32 = 0;

        assert(function.view.span().end() <= context.source.len);
        assert(name.len > 0);
        assert(entry.state != .overflowed);

        for (0..entry_count_max + 1) |_| {
            if (position == entry.count) {
                if (entry.state != .open) break;
                if (!entry.extend(context)) break;
            }

            const statement = entry.statements[position];

            const outcome = entry_step(
                context,
                file_index,
                function,
                trivial_memo,
                &.{ .kind = entry.kinds[position], .name = name, .statement = statement },
                &aliases,
                &alias_count,
            );

            if (outcome) |result| return result;

            position += 1;
        }

        if (entry.state == .overflowed) return null;
        return false;
    }
};

const FileIndex = struct {
    enum_count: u32,
    enum_overflowed: bool,
    exempt_subclasses: [exempt_subclass_count_max][]const u8,
    fieldless_enums: [fieldless_enum_count_max][]const u8,
    js_index: js_parameters.Index,
    mark_count: u32,
    marks: [module_mark_count_max]u32,
    subclass_count: u32,
    subclass_overflowed: bool,

    fn build(index: *FileIndex, context: *const Context) void {
        index.enum_count = 0;
        index.enum_overflowed = false;
        index.subclass_count = 0;
        index.subclass_overflowed = false;

        index.js_index.build(context);
        index.build_marks(context);
        index.build_structs(context);

        assert(index.enum_count <= fieldless_enum_count_max);
    }

    fn build_marks(index: *FileIndex, context: *const Context) void {
        assert(context.front.node_count() > 0);

        index.mark_count = 0;

        if (context.front.language != .python) return;
        if (std.mem.find(u8, context.source, pytest_mark_name) == null) return;

        for (context.front.nodes_of(.declaration)) |position| {
            const declaration = context.view(position).python;
            const assign = declaration.as_assign() orelse continue;
            const target = declaration.child_first() orelse continue;
            if (assign.value() == null) continue;
            if (!std.mem.eql(u8, target.text(context.source), pytest_mark_name)) continue;
            if (index.mark_count == module_mark_count_max) return;

            index.marks[index.mark_count] = position;
            index.mark_count += 1;
        }

        assert(index.mark_count <= module_mark_count_max);
    }

    fn build_structs(index: *FileIndex, context: *const Context) void {
        for (context.front.nodes_of(.@"struct")) |position| {
            const held = context.view(position);
            const container = held.as_container() orelse continue;
            const token = container.name_token() orelse continue;
            const name = context.front_text(token);

            assert(held.category() == .@"struct");
            assert(name.len > 0);

            if (is_a_fieldless_enum(context, held)) {
                index.enum_add(name);
            } else if (derives_a_python_enum(context, container)) {
                index.enum_add(name);
            } else {}

            if (derives_an_exempt_type(context, container)) index.subclass_add(name);
        }

        if (context.front.language == .python) index.propagate_python_bases(context);

        assert(index.subclass_count <= exempt_subclass_count_max);
    }

    fn propagate_python_bases(index: *FileIndex, context: *const Context) void {
        assert(context.front.language == .python);
        assert(index.enum_count <= fieldless_enum_count_max);

        for (0..enum_inheritance_depth_max) |_| {
            const before_enums = index.enum_count;
            const before_subclasses = index.subclass_count;

            for (context.front.nodes_of(.@"struct")) |position| {
                const held = context.view(position);
                const container = held.as_container() orelse continue;
                const token = container.name_token() orelse continue;
                const name = context.front_text(token);

                if (container_derives_from(
                    context,
                    container,
                    index.fieldless_enums[0..index.enum_count],
                )) {
                    index.enum_add(name);
                }

                if (container_derives_from(
                    context,
                    container,
                    index.exempt_subclasses[0..index.subclass_count],
                )) {
                    index.subclass_add(name);
                }
            }

            if (index.enum_count == before_enums) {
                if (index.subclass_count == before_subclasses) break;
            }
        }
    }

    fn enum_add(index: *FileIndex, name: []const u8) void {
        assert(name.len > 0);
        assert(index.enum_count <= fieldless_enum_count_max);

        if (list_contains(index.fieldless_enums[0..index.enum_count], name)) return;

        if (index.enum_count == fieldless_enum_count_max) {
            index.enum_overflowed = true;

            return;
        }

        index.fieldless_enums[index.enum_count] = name;
        index.enum_count += 1;
    }

    fn subclass_add(index: *FileIndex, name: []const u8) void {
        assert(name.len > 0);
        assert(index.subclass_count <= exempt_subclass_count_max);

        if (list_contains(index.exempt_subclasses[0..index.subclass_count], name)) return;

        if (index.subclass_count == exempt_subclass_count_max) {
            index.subclass_overflowed = true;

            return;
        }

        index.exempt_subclasses[index.subclass_count] = name;
        index.subclass_count += 1;
    }

    fn has_fieldless_enum(index: *const FileIndex, context: *const Context, text: []const u8) bool {
        assert(index.enum_count <= fieldless_enum_count_max);

        if (text.len == 0) return false;
        if (!is_identifier(text)) return false;
        if (list_contains(index.fieldless_enums[0..index.enum_count], text)) return true;
        if (!index.enum_overflowed) return false;
        return names_a_fieldless_enum(context, text);
    }

    fn has_exempt_subclass(
        index: *const FileIndex,
        context: *const Context,
        text: []const u8,
    ) bool {
        assert(index.subclass_count <= exempt_subclass_count_max);

        if (text.len == 0) return false;
        if (!is_identifier(text)) return false;
        if (list_contains(index.exempt_subclasses[0..index.subclass_count], text)) return true;
        if (!index.subclass_overflowed) return false;
        return names_an_exempt_subclass(context, text);
    }
};

const Missing = struct {
    count: u32,
    names: [parameter_count_max][]const u8,

    const Collect = struct {
        block: ?View,
        closed_cache: *closed_types.Cache,
        context: *const Context,
        domains: *Domains,
        entry: *Entry,
        file_index: *const FileIndex,
        function: Function,
        node: View,
        static_method: bool,
        trivial_memo: *trivial_assert.Memo,
    };

    fn collect(missing: *Missing, input: *const Collect) void {
        assert(input.function.view.span().end() <= input.context.source.len);

        const context = input.context;

        if (input.block) |block| assert(block.span().end() <= context.source.len);

        missing.count = 0;

        if (is_python_exempt_function(context, input.node, input.function)) return;

        if (language_parameters.is_go_exempt_test_function(context, input.node, input.function)) {
            return;
        }

        if (context.front.language == .go) missing.collect_go_receiver(input);

        var parameters = input.function.parameters();

        for (0..parameter_count_max + 1) |_| {
            const parameter = parameters.next() orelse break;

            if (parameter.name) |position| missing.collect_named(input, parameter, position);

            if (context.front.language == .rust) {
                missing.collect_rust_pattern(input, parameter);

                continue;
            }

            if (parameter.name != null) continue;
            if (!js_parameters.is_javascript(context)) continue;

            missing.collect_destructured(input, parameter);
        }

        assert(missing.count <= parameter_count_max);
    }

    fn collect_named(
        missing: *Missing,
        input: *const Collect,
        parameter: Parameter,
        position: u32,
    ) void {
        assert(input.context.front_token(position).end() <= parameter.span.end());

        const context = input.context;
        const name = context.front_text(position);

        assert(name.len > 0);
        assert(missing.count <= parameter_count_max);

        if (!input.static_method) {
            if (is_skipped(context, name)) return;
        }

        if (context.front.language == .rust) {
            if (language_parameters.rust_names_an_item(context, position)) return;
        }

        if (is_python_keyword_variadic(context, parameter)) return;
        if (is_python_test_fixture(context, &.{
            .file_index = input.file_index,
            .function = input.function,
            .name = name,
            .node = input.node,
        })) return;

        if (!is_assertable(
            context,
            input.file_index,
            input.closed_cache,
            input.function,
            parameter,
        )) return;

        if (asserted_at_entry(
            context,
            input.file_index,
            input.function,
            input.trivial_memo,
            input.entry,
            input.block,
            name,
        )) return;

        if (returned_comptime_validated(
            context,
            input.function,
            parameter,
            input.block,
            name,
        )) return;

        if (forwards_a_variadic(context, parameter, position)) return;
        if (input.domains.accepts(context, input.function, parameter)) return;

        if (missing.count < parameter_count_max) {
            missing.names[missing.count] = name;
            missing.count += 1;
        }
    }

    fn collect_destructured(missing: *Missing, input: *const Collect, parameter: Parameter) void {
        assert(parameter.node == .javascript);

        const context = input.context;

        assert(js_parameters.is_javascript(context));
        assert(missing.count <= parameter_count_max);

        var bindings: [parameter_count_max]js_parameters.DestructuredBinding = undefined;

        const count = js_parameters.collect_destructured_bindings(
            context,
            &input.file_index.js_index,
            input.function,
            parameter,
            &bindings,
        );

        for (bindings[0..count]) |binding| {
            if (binding.exempt) continue;
            if (is_skipped(context, binding.name)) continue;

            if (asserted_at_entry(
                context,
                input.file_index,
                input.function,
                input.trivial_memo,
                input.entry,
                input.block,
                binding.name,
            )) continue;

            if (missing.count == parameter_count_max) break;

            missing.names[missing.count] = binding.name;
            missing.count += 1;
        }
    }

    fn collect_go_receiver(missing: *Missing, input: *const Collect) void {
        const context = input.context;

        assert(context.front.language == .go);
        assert(missing.count == 0);

        const parameter = language_parameters.go_receiver_parameter(
            context,
            input.function,
        ) orelse return;
        const position = parameter.name orelse return;
        const name = context.front_text(position);
        if (name.len == 0) return;
        if (is_skipped(context, name)) return;

        if (!is_assertable(
            context,
            input.file_index,
            input.closed_cache,
            input.function,
            parameter,
        )) return;

        if (asserted_at_entry(
            context,
            input.file_index,
            input.function,
            input.trivial_memo,
            input.entry,
            input.block,
            name,
        )) return;

        missing.names[missing.count] = name;
        missing.count += 1;
    }

    fn collect_rust_pattern(missing: *Missing, input: *const Collect, parameter: Parameter) void {
        const context = input.context;

        assert(context.front.language == .rust);
        assert(parameter.node == .rust);

        var bindings: [parameter_count_max]language_parameters.RustBinding = undefined;

        const count = language_parameters.collect_rust_pattern_bindings(
            context,
            parameter,
            &bindings,
        );

        for (bindings[0..count]) |binding| {
            if (binding.by_reference) continue;
            if (is_skipped(context, binding.name)) continue;

            if (binding.type_text.len > 0) {
                if (!rust_type_text_assertable(
                    context,
                    input.file_index,
                    input.function,
                    binding.type_text,
                )) continue;
            }

            if (asserted_at_entry(
                context,
                input.file_index,
                input.function,
                input.trivial_memo,
                input.entry,
                input.block,
                binding.name,
            )) continue;

            if (missing.count == parameter_count_max) break;

            missing.names[missing.count] = binding.name;
            missing.count += 1;
        }
    }

    pub fn format(missing: Missing, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(missing.count > 0);
        assert(missing.count <= parameter_count_max);

        for (missing.names[0..missing.count], 0..) |name, index| {
            if (index > 0) try writer.writeAll(", ");

            try writer.writeAll(scan.utf8_or(&.{ .bytes = name, .fallback = "the name" }));
        }
    }
};

const RunState = struct {
    closed_cache: *closed_types.Cache,
    context: *const Context,
    domains: *Domains,
    file_index: *const FileIndex,
    sink: *Sink,
    trivial_memo: *trivial_assert.Memo,
};

pub const PythonTypingKind = enum {
    annotated,
    class_variable,
    final,
    literal,
    optional,
    other,
    type_alias,
    @"union",
};

const PythonGeneric = struct {
    head: []const u8,
    inner: []const u8,
};

const PythonTypeItem = struct {
    scope: ?u32,
    text: []const u8,
};

const PythonScanner = struct {
    depth: u32,
    escaped: bool,
    quote: u8,

    const Event = enum {
        closed,
        inside_string,
        opened,
        plain,
    };

    const empty: PythonScanner = .{ .depth = 0, .escaped = false, .quote = 0 };

    fn step(scanner: *PythonScanner, byte: u8) Event {
        assert(scanner.depth <= std.math.maxInt(u32));

        if (scanner.quote != 0) {
            if (scanner.escaped) {
                scanner.escaped = false;
            } else if (byte == '\\') {
                scanner.escaped = true;
            } else if (byte == scanner.quote) {
                scanner.quote = 0;
            } else {}

            return .inside_string;
        }

        switch (byte) {
            '\'', '"' => {
                scanner.quote = byte;

                return .inside_string;
            },
            '(', '[', '{' => {
                scanner.depth += 1;

                return .opened;
            },
            ')', ']', '}' => {
                scanner.depth -|= 1;

                return .closed;
            },
            else => return .plain,
        }
    }
};

const PythonGenericStep = enum {
    closed,
    failed,
    unhandled,
};

const Chain = struct {
    count: u32,
    links: [links_max]Link,

    const Link = struct {
        body: View,
        branch: ?View,
    };

    const links_max: u32 = 16;

    fn of(context: *const Context, statement: View) ?Chain {
        assert(statement.category() == .branch);
        assert(statement.span().end() <= context.source.len);

        var chain: Chain = .{ .count = 0, .links = undefined };
        var branch = statement;

        for (0..links_max) |_| {
            const header = (branch.as_statement() orelse return null).header() orelse return null;
            var children = branch.children();
            var following: ?View = null;

            for (0..children.remaining) |_| {
                const child = children.next() orelse break;
                if (child.index() <= header.index()) continue;
                if (chain.count == links_max) return null;

                following = alternative_branch(context, child);

                if (following != null) break;

                chain.links[chain.count] = link_of(context, &.{
                    .branch = branch,
                    .child = child,
                }) orelse return null;

                chain.count += 1;
            }

            branch = following orelse return if (chain.count == 0) null else chain;
        }

        return null;
    }

    fn link_of(
        context: *const Context,
        options: *const struct { branch: View, child: View },
    ) ?Link {
        assert(options.child.index() > options.branch.index());
        assert(options.child.span().end() <= context.source.len);

        if (is_alternative_clause(context, options.child)) {
            const body = control_body(options.child) orelse return null;

            return .{ .body = block_within(body), .branch = options.child };
        }

        return .{
            .body = block_within(options.child),
            .branch = if (follows_else(context, options.child)) null else options.branch,
        };
    }
};

const Decorators = struct {
    count: u32,
    items: [decorator_count_max]View,
};

const IntSpec = struct {
    bits: ?u16,
    name: []const u8,
    signed: bool,
};

const MathLimit = struct {
    kind: enum { max, min },
    raised: bool,
    specification: IntSpec,
};

const CmpOp = enum {
    equal,
    greater,
    greater_equal,
    less,
    less_equal,
    not_equal,

    fn flip(operator: CmpOp) CmpOp {
        return switch (operator) {
            .equal => .equal,
            .greater => .less,
            .greater_equal => .less_equal,
            .less => .greater,
            .less_equal => .greater_equal,
            .not_equal => .not_equal,
        };
    }
};

const CmpSplit = struct {
    left: TokenRange,
    operator: CmpOp,
    right: TokenRange,
};

const stub_body = "...";
const scan = scylla.scan;
const stream = scylla.stream;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Assert all function arguments and return values, pre/postconditions and " ++
                "invariants. A function must not operate blindly on data it has not checked.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 7: \"[...] the validity of parameters must be checked inside " ++
                "each function.\"",
        },
    },
    .code = "TS022",
    .default_on = false,
    .description = "A function asserts what it expects of its parameters, so a wrong argument " ++
        "fails at the call it came from.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "assert-parameters",
    .severity = .warning,
    .summary = "Assert a function's arguments before operating on them",
    .url = "",
};

const callback_alias_count_max: u32 = 64;
const decorator_count_max: u32 = 32;
const entry_count_max: u32 = 64;
const module_mark_count_max: u32 = 64;
const pytest_mark_name = "pytestmark";
const python_test_directories = [_][]const u8{ "test", "testing", "tests" };
const enum_inheritance_depth_max: u32 = 8;
const enum_word = "enum";
const exempt_subclass_count_max: u32 = 64;
const fieldless_enum_count_max: u32 = 128;
const keyword_variadic_marker = "**";
const non_exhaustive_name = "_";
const none_type_name = "types.NoneType";
const payload_markers = "(:{";

const python_enum_bases = [_][]const u8{
    "Choices",
    "Enum",
    "IntEnum",
    "IntegerChoices",
    "StrEnum",
    "TextChoices",
    "django.db.models.Choices",
    "django.db.models.IntegerChoices",
    "django.db.models.TextChoices",
    "enum.Enum",
    "enum.IntEnum",
    "enum.StrEnum",
    "models.Choices",
    "models.IntegerChoices",
    "models.TextChoices",
};

const python_lineage_max: u32 = 16;
const python_owner_depth_max: u32 = 16;
const qualified_bytes_max: u32 = 256;
const root_node: u32 = 0;
const quote_bytes = "\"'";
const type_word = "type";
const union_word = "union";
const typeof_alias_max: u32 = 4;

const single_condition_helpers = [_][]const u8{
    "#assert",
    "False",
    "True",
    "assert",
    "assertFalse",
    "assertTrue",
    "assert_contextless",
    "assertf",
    "debug_assert",
    "ensure",
    "ensure_contextless",
    "ensuref",
    "expect",
    "expectf",
    "ok",
};

pub fn run(context: *const Context, sink: *Sink) void {
    var remote_cache: remote_domains.Cache = undefined;
    var closed_cache: closed_types.Cache = undefined;
    var file_index: FileIndex = undefined;
    var domains: Domains = .empty;

    remote_cache.init();
    closed_cache.init();
    file_index.build(context);

    domains.remote = &remote_cache;

    var trivial_memo: trivial_assert.Memo = .empty;

    const state: RunState = .{
        .closed_cache = &closed_cache,
        .context = context,
        .domains = &domains,
        .file_index = &file_index,
        .sink = sink,
        .trivial_memo = &trivial_memo,
    };

    var nodes = support.functions_and_bound_lambdas(context);

    for (0..context.front.node_count()) |_| {
        const node = nodes.next() orelse break;

        analyze_callable(&state, node);
    }
}

fn analyze_callable(state: *const RunState, node: View) void {
    const context = state.context;

    assert(node.index() < context.front.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (support.is_anonymous_function_expression(node)) {
        if (support.bound_name_of(context, node) == null) {
            if (!is_default_export(node)) return;
        }
    }

    const function = node.as_function() orelse return;
    const body = function.body();
    const bodiless = body == null and is_bodiless(context, node);
    if (bodiless) return;

    const entry_block: ?View = if (body) |held|
        if (held.category() == .block) held else null
    else
        null;

    if (entry_block) |block| {
        if (is_stub_body(context, block)) return;
    }

    if (function.parameters_span() == null) return;

    var entry: Entry = undefined;
    var missing: Missing = undefined;

    entry.begin(entry_block);

    missing.collect(&.{
        .block = entry_block,
        .closed_cache = state.closed_cache,
        .context = context,
        .domains = state.domains,
        .entry = &entry,
        .file_index = state.file_index,
        .function = function,
        .node = node,
        .static_method = support.is_static_method(context, node),
        .trivial_memo = state.trivial_memo,
    });

    if (missing.count == 0) return;

    switch (context.front.language) {
        .javascript, .rust, .typescript => {},
        .css, .go, .markup, .odin, .python, .zig => {
            const extra: u32 = @intFromBool(
                context.front.language == .go and function.receiver() != null,
            );

            assert(missing.count <= function.parameters().count() + extra);
        },
    }

    const parameters = function.parameters_span().?;

    assert(missing.count <= parameter_count_max);
    assert(parameters.end() <= context.source.len);

    state.sink.report_formatted(
        parameters,
        "the function does not assert {f} at entry",
        .{missing},
    );
}

fn is_default_export(node: View) bool {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    const unwrapped = support.unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return false;

    return parent.javascript.kind() == .export_statement;
}

fn is_bodiless(context: *const Context, node: View) bool {
    assert(node.as_function() != null);

    if (node.category() == .lambda) return false;

    assert(node.category() == .function);

    if (js_parameters.is_javascript(context)) return true;

    return !carries_a_body(context, node);
}

fn carries_a_body(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    const span = function.span();
    const body = context.tokens_in(span);

    assert(span.end() <= context.source.len);

    if (body.len > 0) {
        const last = body[body.len - 1];
        const bodies = context.conventions.pointer_boundary_bodies;

        if (last.is_punctuation(.semicolon)) return false;
        if (scan.word_listed(bodies, context.text(last))) return false;
    }

    const after = stream.index_starting_from(scylla.Token, context.tokens, span.end());

    assert(after <= context.tokens.len);

    if (after == context.tokens.len) return true;
    return !context.tokens[after].is_punctuation(.semicolon);
}

fn is_stub_body(context: *const Context, block: View) bool {
    assert(block.span().end() <= context.source.len);

    var children = block.children();
    var statement = children.next() orelse return false;

    if (context.front.language == .python) {
        if (is_docstring(context, statement)) {
            statement = children.next() orelse return true;
        }

        if (children.next() != null) return false;

        const tokens = context.tokens_in(statement.span());

        assert(statement.span().end() <= context.source.len);

        if (tokens.len == 1) {
            const word = context.text(tokens[0]);

            return std.mem.eql(u8, word, stub_body) or std.mem.eql(u8, word, "pass");
        }

        return is_raise_not_implemented(context, tokens);
    }

    if (children.next() != null) return false;

    const tokens = context.tokens_in(statement.span());

    assert(statement.span().end() <= context.source.len);

    if (tokens.len != 1) return false;
    return std.mem.eql(u8, context.text(tokens[0]), stub_body);
}

fn is_raise_not_implemented(context: *const Context, tokens: []const scylla.Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.front.language == .python);

    if (tokens.len < 2) return false;
    if (!std.mem.eql(u8, context.text(tokens[0]), "raise")) return false;

    var after: usize = 0;

    if (std.mem.eql(u8, context.text(tokens[1]), "NotImplementedError")) {
        after = 2;
    } else if (is_builtins_not_implemented(context, tokens)) {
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

fn is_builtins_not_implemented(context: *const Context, tokens: []const scylla.Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.front.language == .python);

    if (tokens.len < 4) return false;
    if (!std.mem.eql(u8, context.text(tokens[1]), "builtins")) return false;
    if (!std.mem.eql(u8, context.text(tokens[2]), ".")) return false;
    return std.mem.eql(u8, context.text(tokens[3]), "NotImplementedError");
}

fn is_python_keyword_variadic(context: *const Context, parameter: Parameter) bool {
    if (context.front.language != .python) return false;
    if (!parameter.variadic) return false;

    assert(parameter.span.offset <= context.source.len);

    const before = scan.trim_ascii(context.source[0..parameter.span.offset]);

    return std.mem.endsWith(u8, before, keyword_variadic_marker);
}

fn is_skipped(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    for (context.conventions.parameter_skip_names) |skipped| {
        assert(skipped.len > 0);

        if (skipped[skipped.len - 1] == '*') {
            if (std.mem.startsWith(u8, name, skipped[0 .. skipped.len - 1])) return true;

            continue;
        }

        if (std.mem.eql(u8, name, skipped)) return true;
    }

    return false;
}

fn is_assertable(
    context: *const Context,
    file_index: *const FileIndex,
    closed_cache: *closed_types.Cache,
    function: Function,
    parameter: Parameter,
) bool {
    assert(parameter.span.end() <= context.source.len);
    assert(function.view.span().end() <= context.source.len);

    const span = parameter.type_span orelse return true;
    const text = unquoted(context, scan.trim_ascii(context.span_text(span)));

    if (rust_alias_exempt(context, file_index, function, parameter)) return false;

    assert(span.offset >= parameter.span.offset);
    assert(text.len <= span.length);

    if (text.len == 0) return true;

    if (context.conventions.types_are_values) {
        if (std.mem.eql(u8, text, type_word)) return false;
    }

    if (language_parameters.is_odin_comptime_typeid(context, parameter, text)) return false;
    if (scan.word_listed(context.conventions.boolean_type_names, text)) return false;
    if (names_an_exempt_type(context, text)) return false;

    if (js_parameters.is_javascript(context)) {
        if (file_index.has_exempt_subclass(context, text)) return false;
        return !js_parameters.type_is_exempt(context, &file_index.js_index, function, parameter);
    }

    if (context.front.language == .python) {
        if (python_imported_type(context, text).exempt) return false;
    }

    if (names_a_function(context, function, text)) return false;
    if (file_index.has_fieldless_enum(context, text)) return false;

    if (closed_types.names_a_closed_type_cached(
        context,
        closed_cache,
        function,
        parameter,
        text,
    )) return false;

    if (zig_std_closed_exempt(context, function, parameter, text)) return false;
    if (is_python_closed_type(context, file_index, function, text)) return false;
    if (file_index.has_exempt_subclass(context, text)) return false;

    for (context.conventions.parameter_exempt_prefixes) |prefix| {
        assert(prefix.len > 0);

        if (std.mem.startsWith(u8, text, prefix)) return false;
    }

    return true;
}

fn names_an_exempt_type(context: *const Context, text: []const u8) bool {
    if (text.len == 0) return false;

    if (context.front.language == .python) {
        if (std.mem.eql(u8, text, "None")) return true;
    }

    if (scan.word_listed(context.conventions.parameter_valueless_types, text)) return true;
    return context.settings.parameter_exempt_types.contains(text);
}

fn unquoted(context: *const Context, text: []const u8) []const u8 {
    assert(text.len <= context.source.len);

    if (!context.conventions.forward_references_are_strings) return text;
    if (!is_single_quoted_literal(text)) return text;
    return scan.trim_ascii(text[1 .. text.len - 1]);
}

fn is_single_quoted_literal(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return false;
    if (std.mem.findScalar(u8, quote_bytes, text[0]) == null) return false;
    if (text[text.len - 1] != text[0]) return false;

    const quote = text[0];
    var escaped = false;

    for (text[1 .. text.len - 1]) |byte| {
        if (escaped) {
            escaped = false;

            continue;
        }

        if (byte == '\\') {
            escaped = true;

            continue;
        }

        if (byte == quote) return false;
    }

    return !escaped;
}

fn zig_std_closed_exempt(
    context: *const Context,
    function: Function,
    parameter: Parameter,
    text: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (context.front.language != .zig) return false;
    if (text.len == 0) return false;

    if (text[0] == '?') {
        const inner = scan.trim_ascii(text[1..]);
        if (inner.len == 0) return false;
        if (remote_domains.forces_an_optional(context, function, parameter)) return false;
        return remote_domains.zig_closed_std_type(context, function.view, inner);
    }

    return remote_domains.zig_closed_std_type(context, function.view, text);
}

fn is_python_closed_type(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    text: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(text.len <= context.source.len);

    if (context.front.language != .python) return false;
    if (text.len == 0) return false;

    var stack: [32]PythonTypeItem = undefined;
    var count: u32 = 1;

    stack[0] = .{ .scope = enclosing_python_class(function.view), .text = text };

    for (0..64) |_| {
        if (count == 0) return true;

        count -= 1;

        const item = stack[count];
        const current = python_peel_wrappers(context, item.text);
        if (current.len == 0) return false;

        if (python_has_top_level_byte(current, '|')) {
            if (!python_push_split(
                current,
                .{ .allow_trailing = false, .scope = item.scope, .separator = '|' },
                &stack,
                &count,
            )) return false;

            continue;
        }

        if (python_split_generic(current)) |generic| {
            switch (python_generic_step(context, &generic, item.scope, &stack, &count)) {
                .closed => continue,
                .failed => return false,
                .unhandled => {},
            }
        }

        if (python_atomic_closed(context, file_index, function, current)) continue;
        if (python_member_closed(context, item.scope, current)) continue;

        if (python_resolve_alias(context, item.scope, current)) |resolved| {
            if (count == stack.len) return false;

            stack[count] = resolved;
            count += 1;

            continue;
        }

        return false;
    }

    return false;
}

fn python_generic_step(
    context: *const Context,
    generic: *const PythonGeneric,
    scope: ?u32,
    stack: *[32]PythonTypeItem,
    count: *u32,
) PythonGenericStep {
    assert(context.front.language == .python);
    assert(generic.head.len > 0);
    assert(count.* <= stack.len);
    if (scope) |held| assert(held < context.front.node_count());

    switch (python_typing_kind(context, generic.head)) {
        .optional => {
            if (generic.inner.len == 0) return .failed;
            if (count.* == stack.len) return .failed;

            stack[count.*] = .{ .scope = scope, .text = generic.inner };
            count.* += 1;

            return .closed;
        },
        .@"union" => {
            if (generic.inner.len == 0) return .failed;

            if (!python_push_split(
                generic.inner,
                .{ .allow_trailing = true, .scope = scope, .separator = ',' },
                stack,
                count,
            )) return .failed;

            return .closed;
        },
        .literal => return if (generic.inner.len == 0) .failed else .closed,
        .annotated, .class_variable, .final, .other, .type_alias => return .unhandled,
    }
}

fn python_atomic_closed(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    text: []const u8,
) bool {
    assert(text.len > 0);
    assert(function.view.span().end() <= context.source.len);

    if (std.mem.eql(u8, text, "bool")) return true;
    if (std.mem.eql(u8, text, "builtins.bool")) return true;
    if (std.mem.eql(u8, text, "None")) return true;
    if (std.mem.eql(u8, text, none_type_name)) return true;
    if (python_imported_type(context, text).none_type) return true;
    if (file_index.has_fieldless_enum(context, text)) return true;
    return names_a_function(context, function, text);
}

fn python_peel_wrappers(context: *const Context, raw: []const u8) []const u8 {
    assert(raw.len <= context.source.len);

    var current = scan.trim_ascii(raw);

    for (0..8) |_| {
        if (current.len == 0) break;

        const before = current;

        if (is_single_quoted_literal(current)) {
            current = scan.trim_ascii(current[1 .. current.len - 1]);

            continue;
        }

        if (python_parens_wrap(current)) {
            current = scan.trim_ascii(current[1 .. current.len - 1]);

            continue;
        }

        if (python_split_generic(current)) |generic| {
            switch (python_typing_kind(context, generic.head)) {
                .annotated => {
                    current = python_first_argument(generic.inner);

                    continue;
                },
                .class_variable, .final => {
                    current = scan.trim_ascii(generic.inner);

                    continue;
                },
                .literal, .optional, .other, .type_alias, .@"union" => {},
            }
        }

        if (current.len == before.len) {
            if (current.ptr == before.ptr) break;
        }
    }

    return current;
}

fn python_parens_wrap(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return false;
    if (text[0] != '(') return false;
    if (text[text.len - 1] != ')') return false;

    var scanner = PythonScanner.empty;

    for (text, 0..) |byte, index| {
        const was_zero = scanner.depth == 0;
        const event = scanner.step(byte);

        if (event == .closed) {
            if (was_zero) return false;
            if (scanner.depth == 0) return index + 1 == text.len;
        }
    }

    return false;
}

fn python_has_top_level_byte(text: []const u8, needle: u8) bool {
    assert(text.len > 0);
    assert(needle != 0);

    var scanner = PythonScanner.empty;

    for (text) |byte| {
        if (scanner.step(byte) != .plain) continue;
        if (scanner.depth != 0) continue;
        if (byte == needle) return true;
    }

    return false;
}

fn python_push_split(
    text: []const u8,
    options: struct {
        allow_trailing: bool,
        scope: ?u32,
        separator: u8,
    },
    stack: *[32]PythonTypeItem,
    count: *u32,
) bool {
    assert(text.len > 0);
    assert(count.* <= stack.len);
    assert(options.separator == '|' or options.separator == ',');

    var scanner = PythonScanner.empty;
    var start: usize = 0;
    var pushed: u32 = 0;

    for (text, 0..) |byte, index| {
        if (scanner.step(byte) != .plain) continue;
        if (scanner.depth != 0) continue;
        if (byte != options.separator) continue;

        const arm = scan.trim_ascii(text[start..index]);
        if (arm.len == 0) return false;
        if (count.* == stack.len) return false;

        stack[count.*] = .{ .scope = options.scope, .text = arm };
        count.* += 1;
        pushed += 1;
        start = index + 1;
    }

    const tail = scan.trim_ascii(text[start..]);

    if (tail.len == 0) {
        if (!options.allow_trailing) return false;
        return pushed > 0;
    }

    if (count.* == stack.len) return false;

    stack[count.*] = .{ .scope = options.scope, .text = tail };
    count.* += 1;

    return true;
}

fn python_first_argument(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var scanner = PythonScanner.empty;

    for (text, 0..) |byte, index| {
        if (scanner.step(byte) != .plain) continue;
        if (scanner.depth != 0) continue;
        if (byte == ',') return scan.trim_ascii(text[0..index]);
    }

    return scan.trim_ascii(text);
}

fn python_split_generic(text: []const u8) ?PythonGeneric {
    assert(text.len > 0);

    if (text[text.len - 1] != ']') return null;

    const open = std.mem.findScalar(u8, text, '[') orelse return null;
    if (open == 0) return null;

    var scanner = PythonScanner.empty;

    for (text[open..], open..) |byte, index| {
        const was_zero = scanner.depth == 0;
        const event = scanner.step(byte);

        if (event == .closed) {
            if (was_zero) return null;

            if (scanner.depth == 0) {
                if (index + 1 != text.len) return null;

                return .{
                    .head = scan.trim_ascii(text[0..open]),
                    .inner = scan.trim_ascii(text[open + 1 .. text.len - 1]),
                };
            }
        }
    }

    return null;
}

fn python_typing_kind(context: *const Context, raw_head: []const u8) PythonTypingKind {
    assert(context.front.language == .python);
    assert(raw_head.len <= context.source.len);

    const head = scan.trim_ascii(raw_head);
    if (head.len == 0) return .other;

    const direct = python_typing_kind_exact(head);
    if (direct != .other) return direct;

    return python_imported_type(context, head).typing;
}

fn python_imported_type(context: *const Context, text: []const u8) TypeMemo.Imported {
    assert(context.front.language == .python);
    assert(text.len <= context.source.len);

    const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
    const head = text[0..dot];
    if (head.len == 0) return .none;
    if (!is_identifier(head)) return .none;

    var origins = context.origins_of(head);
    var origin = origins.next() orelse return .none;
    const memo = &context.type_memo().imported;
    if (memo.find(.{ .text = text })) |found| return found.*;

    var buffer: [qualified_bytes_max]u8 = undefined;
    var imported: TypeMemo.Imported = .none;

    for (0..context.front.nodes_of(.import).len) |_| {
        if (origin.qualified(text[dot..], &buffer)) |qualified| {
            if (names_an_exempt_type(context, qualified)) imported.exempt = true;
            if (scan.word_in(&python_enum_bases, qualified)) imported.enum_base = true;
            if (std.mem.eql(u8, qualified, none_type_name)) imported.none_type = true;
            if (imported.typing == .other) imported.typing = python_typing_kind_exact(qualified);
        }

        origin = origins.next() orelse break;
    }

    return memo.insert(.{ .text = text }, imported).*;
}

fn python_typing_kind_exact(name: []const u8) PythonTypingKind {
    assert(name.len > 0);

    const short = std.mem.cutPrefix(u8, name, "typing.") orelse
        std.mem.cutPrefix(u8, name, "typing_extensions.") orelse
        name;

    if (std.mem.eql(u8, short, "Annotated")) return .annotated;
    if (std.mem.eql(u8, short, "ClassVar")) return .class_variable;
    if (std.mem.eql(u8, short, "Final")) return .final;
    if (std.mem.eql(u8, short, "Literal")) return .literal;
    if (std.mem.eql(u8, short, "Optional")) return .optional;
    if (std.mem.eql(u8, short, "TypeAlias")) return .type_alias;
    if (std.mem.eql(u8, short, "Union")) return .@"union";
    return .other;
}

fn python_member_closed(context: *const Context, scope: ?u32, text: []const u8) bool {
    assert(context.front.language == .python);
    assert(text.len > 0);
    if (scope) |held| assert(held < context.front.node_count());

    const target = python_find_class(context, scope, text) orelse return false;

    return python_class_is_enum(context, target);
}

fn python_resolve_alias(
    context: *const Context,
    scope: ?u32,
    text: []const u8,
) ?PythonTypeItem {
    assert(context.front.language == .python);
    assert(text.len > 0);
    if (scope) |held| assert(held < context.front.node_count());

    if (std.mem.findScalarLast(u8, text, '.')) |dot| {
        const owner_path = scan.trim_ascii(text[0..dot]);
        const member = scan.trim_ascii(text[dot + 1 ..]);
        if (owner_path.len == 0) return null;
        if (member.len == 0) return null;
        if (!is_identifier(member)) return null;

        const named = python_find_class(context, scope, owner_path) orelse return null;
        const owner = python_member_owner(context, named.index(), member) orelse return null;
        const rhs = python_scoped_alias_rhs(context, owner, member) orelse return null;

        return .{ .scope = owner, .text = rhs };
    }

    if (!is_identifier(text)) return null;

    if (scope) |owner| {
        if (python_scoped_alias_rhs(context, owner, text)) |rhs| {
            return .{ .scope = owner, .text = rhs };
        }
    }

    const rhs = python_type_alias_rhs(context, text) orelse return null;

    return .{ .scope = null, .text = rhs };
}

fn enclosing_python_class(node: View) ?u32 {
    assert(node.index() < node.node_count());

    if (node != .python) return null;

    var current = node.parent();

    for (0..scylla.limits.parse_depth_max) |_| {
        const parent = current orelse return null;

        switch (parent.category()) {
            .@"struct" => return parent.index(),
            .file => return null,
            else => {},
        }

        current = parent.parent();
    }

    return null;
}

fn direct_python_class_owner(node: View) ?u32 {
    assert(node == .python);
    assert(node.index() < node.node_count());

    var current = node.parent();

    for (0..scylla.limits.parse_depth_max) |_| {
        const parent = current orelse return null;

        switch (parent.category()) {
            .@"struct" => return parent.index(),
            .file, .function, .lambda => return null,
            else => {},
        }

        current = parent.parent();
    }

    return null;
}

fn python_find_class(context: *const Context, scope: ?u32, path: []const u8) ?View {
    assert(context.front.language == .python);
    assert(path.len > 0);
    if (scope) |held| assert(held < context.front.node_count());

    var segments = std.mem.splitScalar(u8, path, '.');
    const head_raw = segments.next() orelse return null;
    const first = scan.trim_ascii(head_raw);
    if (first.len == 0) return null;
    if (!is_identifier(first)) return null;

    var current = python_find_leading_class(context, scope, first) orelse return null;

    for (0..enum_inheritance_depth_max) |_| {
        const part_raw = segments.next() orelse return current;
        const part = scan.trim_ascii(part_raw);
        if (part.len == 0) return null;
        if (!is_identifier(part)) return null;

        const owner = python_member_owner(context, current.index(), part) orelse return null;
        current = python_find_member_class(context, owner, part) orelse return null;
    }

    return null;
}

fn python_find_leading_class(context: *const Context, scope: ?u32, name: []const u8) ?View {
    assert(context.front.language == .python);
    assert(name.len > 0);
    if (scope) |held| assert(held < context.front.node_count());

    var cursor = scope;

    for (0..enum_inheritance_depth_max + 1) |_| {
        if (python_find_member_class(context, cursor, name)) |found| return found;

        const held = cursor orelse return null;

        cursor = direct_python_class_owner(context.view(held));
    }

    return null;
}

fn python_find_member_class(context: *const Context, owner: ?u32, name: []const u8) ?View {
    assert(context.front.language == .python);
    assert(name.len > 0);

    const held = context.nodes().first(&.{
        .category = .@"struct",
        .name = name,
        .place = .{ .owner = owner orelse root_node },
    }) orelse return null;

    if (inside_python_function(held)) return null;

    assert(direct_python_class_owner(held) == owner);

    return held;
}

fn python_member_owner(context: *const Context, class: u32, name: []const u8) ?u32 {
    assert(class < context.front.node_count());
    assert(name.len > 0);

    if (scylla.python.identifier.is_private(name)) return class;

    var lineage: [python_lineage_max]u32 = undefined;

    for (python_lineage(context, class, &lineage)) |held| {
        if (python_class_binds(context, held, name)) return held;
    }

    return null;
}

fn python_lineage(context: *const Context, class: u32, out: *[python_lineage_max]u32) []const u32 {
    assert(context.view(class).category() == .@"struct");
    assert(context.front.language == .python);

    var pending: [python_lineage_max]u32 = undefined;
    var pending_count: u32 = 1;
    var visited: [python_lineage_max]u32 = undefined;
    var visited_count: u32 = 0;

    pending[0] = class;

    for (0..python_lineage_max) |_| {
        if (pending_count == 0) break;

        pending_count -= 1;

        const held = pending[pending_count];

        visited[visited_count] = held;
        visited_count += 1;

        python_bases_push(context, held, &pending, &pending_count);
    }

    var count: u32 = 0;

    for (visited[0..visited_count], 1..) |held, after| {
        if (std.mem.findScalar(u32, visited[after..visited_count], held) != null) continue;

        out[count] = held;
        count += 1;
    }

    return out[0..count];
}

fn python_bases_push(
    context: *const Context,
    class: u32,
    pending: *[python_lineage_max]u32,
    pending_count: *u32,
) void {
    assert(class < context.front.node_count());
    assert(pending_count.* < python_lineage_max);

    const node = context.view(class);
    const container = node.as_container() orelse return;
    const owner = direct_python_class_owner(node);
    const start = pending_count.*;
    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const written = base.text(context.source);
        const bracket = std.mem.findScalar(u8, written, '[') orelse written.len;
        const text = scan.trim_ascii(written[0..bracket]);
        if (text.len == 0) continue;

        const resolved = python_find_leading_path(context, owner, text) orelse continue;
        if (resolved.index() == class) continue;
        if (pending_count.* == python_lineage_max) break;

        pending[pending_count.*] = resolved.index();
        pending_count.* += 1;
    }

    std.mem.reverse(u32, pending[start..pending_count.*]);
}

fn python_find_leading_path(context: *const Context, scope: ?u32, path: []const u8) ?View {
    assert(context.front.language == .python);
    assert(path.len > 0);
    if (scope) |held| assert(held < context.front.node_count());

    var segments = std.mem.splitScalar(u8, path, '.');
    const first = scan.trim_ascii(segments.next() orelse return null);
    if (first.len == 0) return null;
    if (!is_identifier(first)) return null;

    var current = python_find_leading_class(context, scope, first) orelse return null;

    for (0..enum_inheritance_depth_max) |_| {
        const part = scan.trim_ascii(segments.next() orelse return current);
        if (part.len == 0) return null;
        if (!is_identifier(part)) return null;

        current = python_find_member_class(context, current.index(), part) orelse return null;
    }

    return null;
}

fn python_class_binds(context: *const Context, class: u32, name: []const u8) bool {
    assert(class < context.front.node_count());
    assert(name.len > 0);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return false,
    };

    const slice = semantic.scope_slice();
    var scopes = context.scopes().opened_by(class);

    for (0..slice.len) |_| {
        const index = scopes.next() orelse break;
        if (slice[index].kind != .class) continue;

        return semantic.binding_newest(index, &.{
            .name = name,
            .source = context.source,
        }) != null;
    }

    return false;
}

fn python_class_is_enum(context: *const Context, target: View) bool {
    assert(context.front.language == .python);
    assert(target.category() == .@"struct");

    var work: [enum_inheritance_depth_max]u32 = undefined;
    var count: u32 = 1;

    work[0] = target.index();

    for (0..enum_inheritance_depth_max) |cursor| {
        if (cursor >= count) break;

        const node = context.view(work[cursor]);
        const container = node.as_container() orelse continue;
        if (derives_a_python_enum(context, container)) return true;

        var bases = container.bases();
        const owner = direct_python_class_owner(node);

        for (0..bases.remaining) |_| {
            const base = bases.next() orelse break;
            const base_text = scan.trim_ascii(base.text(context.source));
            if (base_text.len == 0) continue;

            const resolved = python_find_class(context, owner, base_text) orelse continue;
            if (count == work.len) break;

            work[count] = resolved.index();
            count += 1;
        }
    }

    return false;
}

fn python_scoped_alias_rhs(context: *const Context, owner: u32, name: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(owner < context.front.node_count());
    assert(name.len > 0);

    if (inside_python_function(context.view(owner))) return null;

    var nodes = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .owner = owner },
    });

    return python_alias_rhs(context, &nodes, name);
}

fn python_alias_rhs(context: *const Context, nodes: *Nodes, name: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(name.len > 0);

    for (0..context.front.node_count()) |_| {
        const node = nodes.next() orelse break;
        if (python_declaration_alias_rhs(context, node, name)) |rhs| return rhs;
    }

    return null;
}

fn python_declaration_alias_rhs(context: *const Context, node: View, name: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(node == .python);
    assert(name.len > 0);

    const python = node.python;

    if (python.kind() == .type_alias) {
        const first = python.child_first() orelse return null;
        if (!std.mem.eql(u8, scan.trim_ascii(first.text(context.source)), name)) return null;

        const value = python.children().last() orelse return null;
        if (value.node == first.node) return null;

        return scan.trim_ascii(value.text(context.source));
    }

    const assign = python.as_assign() orelse return null;
    var targets = assign.targets();
    const target = targets.next() orelse return null;
    if (targets.next() != null) return null;
    if (!std.mem.eql(u8, scan.trim_ascii(target.text(context.source)), name)) return null;

    if (assign.annotation()) |annotation| {
        const ann_text = scan.trim_ascii(annotation.text(context.source));
        if (python_typing_kind(context, ann_text) != .type_alias) return null;
    }

    const value = assign.value() orelse return null;
    if (value.kind() == .call) return null;
    return scan.trim_ascii(value.text(context.source));
}

fn python_type_alias_rhs(context: *const Context, name: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(name.len > 0);

    var nodes = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .module,
    });

    return python_alias_rhs(context, &nodes, name);
}

fn inside_python_function(node: View) bool {
    assert(node.index() < node.node_count());

    var current = node.parent();

    for (0..scylla.limits.parse_depth_max) |_| {
        const parent = current orelse return false;
        if (parent.category() == .function) return true;

        current = parent.parent();
    }

    return false;
}

fn names_an_exempt_subclass(context: *const Context, text: []const u8) bool {
    if (text.len == 0) return false;
    if (!is_identifier(text)) return false;

    var containers = context.nodes().nodes_of(&.{ .category = .@"struct", .name = text });

    for (0..context.front.node_count()) |_| {
        const held = containers.next() orelse break;
        const container = held.as_container().?;

        assert(held.category() == .@"struct");

        if (derives_an_exempt_type(context, container)) return true;
    }

    return false;
}

fn derives_an_exempt_type(context: *const Context, container: View.Container) bool {
    assert(container.view.span().end() <= context.source.len);

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const text = scan.trim_ascii(base.text(context.source));

        assert(base.index() > container.view.index());

        if (names_an_exempt_type(context, text)) return true;
    }

    return false;
}

fn names_a_function(context: *const Context, function: Function, text: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);

    if (text.len == 0) return false;
    if (support.names_a_callback_type(context, text)) return true;
    if (references_a_callback_alias(context, text)) return true;
    if (!is_identifier(text)) return false;

    const span = function.view.span();
    const end = if (function.body()) |body| body.span().offset else span.end();

    assert(end >= span.offset);
    assert(end <= context.source.len);

    const signature = context.source[span.offset..end];
    var cursor: usize = 0;

    for (0..signature.len + 1) |_| {
        const found = scan.find(&.{ .haystack = signature[cursor..], .needle = text }) orelse break;
        const at = cursor + found;
        const after = at + text.len;
        const opened = at == 0 or !scan.is_identifier_part(signature[at - 1]);
        const closed = after == signature.len or !scan.is_identifier_part(signature[after]);
        const whole = opened and closed;

        assert(after <= signature.len);

        cursor = after;

        if (!whole) continue;
        if (bounds_a_callback(context, signature[after..])) return true;
    }

    return false;
}

fn references_a_callback_alias(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    if (js_parameters.is_javascript(context)) return false;

    var names = support.referenced_names(context, text);

    for (0..text.len + 1) |_| {
        const name = names.next() orelse return false;
        if (context.callbacks().first(&.{ .name = name }) != null) return true;
    }

    return false;
}

fn list_contains(items: []const []const u8, needle: []const u8) bool {
    assert(needle.len > 0);
    assert(items.len <= fieldless_enum_count_max);

    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }

    return false;
}

fn bounds_a_callback(context: *const Context, rest: []const u8) bool {
    assert(rest.len <= context.source.len);

    const trimmed = std.mem.trimStart(u8, rest, scan.ascii_whitespace);

    assert(trimmed.len <= rest.len);

    if (!std.mem.startsWith(u8, trimmed, ":")) return false;

    const bound = trimmed[1..];
    const end = std.mem.findAny(u8, bound, ",>{") orelse bound.len;

    assert(end <= bound.len);

    return support.carries_a_callback_marker(context, bound[0..end]);
}

fn is_identifier(text: []const u8) bool {
    assert(text.len > 0);

    for (text) |byte| {
        if (!scan.is_identifier_part(byte)) return false;
    }

    return true;
}

fn names_a_fieldless_enum(context: *const Context, text: []const u8) bool {
    if (text.len == 0) return false;
    if (!is_identifier(text)) return false;

    var current = text;

    for (0..enum_inheritance_depth_max) |_| {
        var base_next: ?[]const u8 = null;
        var containers = context.nodes().nodes_of(&.{ .category = .@"struct", .name = current });

        for (0..context.front.node_count()) |_| {
            const held = containers.next() orelse break;
            const container = held.as_container().?;

            assert(held.category() == .@"struct");

            if (is_a_fieldless_enum(context, held)) return true;
            if (derives_a_python_enum(context, container)) return true;

            if (context.front.language == .python) {
                if (python_first_base(context, container)) |base_name| base_next = base_name;
            }
        }

        current = base_next orelse return false;
    }

    return false;
}

fn python_first_base(context: *const Context, container: View.Container) ?[]const u8 {
    assert(context.front.language == .python);
    assert(container.view.span().end() <= context.source.len);

    var bases = container.bases();
    const base = bases.next() orelse return null;
    const base_name = scan.trim_ascii(base.text(context.source));
    if (base_name.len == 0) return null;
    if (!is_identifier(base_name)) return null;
    return base_name;
}

fn container_derives_from(
    context: *const Context,
    container: View.Container,
    known: []const []const u8,
) bool {
    assert(container.view.span().end() <= context.source.len);
    assert(known.len <= fieldless_enum_count_max);

    if (known.len == 0) return false;

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const text = scan.trim_ascii(base.text(context.source));
        if (text.len == 0) continue;
        if (list_contains(known, text)) return true;
    }

    return false;
}

fn derives_a_python_enum(context: *const Context, container: View.Container) bool {
    assert(container.view.span().end() <= context.source.len);

    if (context.front.language != .python) return false;

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const text = scan.trim_ascii(base.text(context.source));

        if (scan.word_in(&python_enum_bases, text)) return true;
        if (python_imported_type(context, text).enum_base) return true;
    }

    return false;
}

fn is_a_fieldless_enum(context: *const Context, held: View) bool {
    assert(held.span().end() <= context.source.len);

    const text = held.text(context.source);
    const open = std.mem.findScalar(u8, text, '{') orelse return false;
    const header = text[0..open];
    const container = held.as_container() orelse return false;

    assert(open < text.len);
    assert(text.len == held.span().length);

    if (!scan.find_word(&.{ .haystack = header, .name = enum_word })) return false;
    if (scan.find_word(&.{ .haystack = header, .name = union_word })) return false;

    var fields = container.fields();

    for (0..fields.remaining + 1) |_| {
        const field = fields.next() orelse return true;
        if (!names_a_variant(context, field)) return false;
    } else unreachable;
}

fn names_a_variant(context: *const Context, field: View) bool {
    assert(field.span().end() <= context.source.len);

    const text = scan.trim_ascii(field.text(context.source));

    assert(text.len <= field.span().length);

    if (std.mem.eql(u8, text, non_exhaustive_name)) return false;
    return std.mem.findAny(u8, text, payload_markers) == null;
}

fn asserted_at_entry(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    entry: *Entry,
    body: ?View,
    name: []const u8,
) bool {
    if (body) |present| assert(present.span().end() <= context.source.len);

    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (entry.state != .overflowed) {
        if (entry.asserts(context, file_index, function, trivial_memo, name)) |held| return held;
    }

    const block = body orelse return false;
    var aliases: [typeof_alias_max][]const u8 = undefined;
    var alias_count: u32 = 0;
    var children = block.children();
    var opening = true;

    assert(block.span().end() <= context.source.len);

    for (0..children.remaining) |_| {
        const statement = children.next() orelse return false;

        if (opening) {
            if (js_parameters.is_javascript(context)) {
                if (js_parameters.is_directive(context, statement)) continue;

                opening = false;
            } else {
                opening = false;

                if (is_docstring(context, statement)) continue;
            }
        }

        const kind = entry_kind(context, statement) orelse return false;

        const outcome = entry_step(
            context,
            file_index,
            function,
            trivial_memo,
            &.{ .kind = kind, .name = name, .statement = statement },
            &aliases,
            &alias_count,
        );

        if (outcome) |result| return result;
    }

    return false;
}

fn entry_step(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    options: *const struct { kind: Entry.Kind, name: []const u8, statement: View },
    aliases: *[typeof_alias_max][]const u8,
    alias_count: *u32,
) ?bool {
    assert(function.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);
    assert(options.name.len > 0);

    const statement = options.statement;
    const name = options.name;

    switch (options.kind) {
        .assertion => return entry_assertion_step(
            context,
            file_index,
            function,
            trivial_memo,
            &.{ .aliases = aliases[0..alias_count.*], .name = name, .statement = statement },
        ),
        .guard => {
            if (Domains.guard_checks_name(context, statement, name)) return true;

            for (aliases[0..alias_count.*]) |alias| {
                if (Domains.guard_checks_name(context, statement, alias)) return true;
            }

            if (guard_condition_mentions(context, statement, name)) return false;
            return null;
        },
        .discard => {
            if (Domains.span_mentions(context, statement.span(), name)) return true;
            return null;
        },
        .declaration => {
            if (!Domains.span_mentions(context, statement.span(), name)) return null;

            const text = statement.text(context.source);

            if (!typeof_alias_record(
                context,
                &.{ .name = name, .text = text },
                aliases,
                alias_count,
            )) {
                return false;
            }

            return null;
        },
        .effect => {
            if (context.front.language == .python) {
                return if (python_reads_name(context, statement, name)) false else null;
            }

            if (Domains.span_mentions(context, statement.span(), name)) return false;
            return null;
        },
    }
}

fn python_reads_name(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    var span = statement.span();

    for (0..context.tokens.len + 1) |_| {
        const mention = Domains.span_mention_first(context, span, name) orelse return false;
        if (!python_names_a_keyword(context, mention)) return true;

        assert(mention.end() <= span.end());

        span = .{ .length = span.end() - mention.end(), .offset = mention.end() };
    }

    return false;
}

fn python_names_a_keyword(context: *const Context, mention: scylla.Span) bool {
    assert(context.front.language == .python);
    assert(mention.length > 0);

    const index = context.lexer_index_at(mention.offset) orelse return false;
    const after = context.significant_after(index) orelse return false;
    if (!context.tokens[after].is_punctuation(.assign)) return false;

    const named = context.view_at(.name, mention.offset) orelse return true;

    return named.span().offset != mention.offset;
}

fn entry_assertion_step(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    options: *const struct { aliases: []const []const u8, name: []const u8, statement: View },
) ?bool {
    assert(function.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);
    assert(options.name.len > 0);

    if (assertion_covers(
        context,
        file_index,
        function,
        trivial_memo,
        options.statement,
        options.name,
    )) return true;

    for (options.aliases) |alias| {
        if (assertion_covers(
            context,
            file_index,
            function,
            trivial_memo,
            options.statement,
            alias,
        )) return true;
    }

    return null;
}

fn guard_condition_mentions(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    const condition = Domains.guard_condition(context, statement) orelse return false;
    if (condition.len == 0) return false;

    const base = @intFromPtr(context.source.ptr);
    const offset: u32 = @intCast(@intFromPtr(condition.ptr) - base);
    const span: scylla.Span = .{ .length = @intCast(condition.len), .offset = offset };

    return Domains.span_mentions(context, span, name);
}

fn typeof_alias_record(
    context: *const Context,
    options: *const struct { name: []const u8, text: []const u8 },
    aliases: *[typeof_alias_max][]const u8,
    alias_count: *u32,
) bool {
    assert(options.text.len <= context.source.len);
    assert(options.name.len > 0);
    assert(alias_count.* <= typeof_alias_max);

    const maybe_alias = typeof_alias(context, &.{ .name = options.name, .text = options.text });
    if (maybe_alias == null) return false;

    if (alias_count.* < typeof_alias_max) {
        aliases[alias_count.*] = maybe_alias.?;
        alias_count.* += 1;
    }

    return true;
}

fn typeof_alias(
    context: *const Context,
    options: *const struct { name: []const u8, text: []const u8 },
) ?[]const u8 {
    const name = options.name;
    const text = options.text;

    assert(text.len <= context.source.len);
    assert(name.len > 0);

    if (context.front.language != .zig) return null;

    const after_const = std.mem.cutPrefix(u8, scan.trim_ascii(text), "const ") orelse return null;
    const eq = std.mem.findScalar(u8, after_const, '=') orelse return null;
    const lhs = scan.trim_ascii(after_const[0..eq]);
    const colon = std.mem.findScalar(u8, lhs, ':') orelse lhs.len;
    const alias = scan.trim_ascii(lhs[0..colon]);
    if (alias.len == 0) return null;
    if (!is_identifier(alias)) return null;

    const rhs = scan.trim_ascii(std.mem.trimEnd(u8, scan.trim_ascii(after_const[eq + 1 ..]), ";"));
    const inner = std.mem.cutPrefix(u8, rhs, "@TypeOf(") orelse return null;
    if (!std.mem.endsWith(u8, inner, ")")) return null;

    const argument = scan.trim_ascii(inner[0 .. inner.len - 1]);
    if (!std.mem.eql(u8, argument, name)) return null;
    return alias;
}

fn returned_comptime_validated(
    context: *const Context,
    function: Function,
    parameter: Parameter,
    body: ?View,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (body) |present| assert(present.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;
    if (!is_comptime_parameter(context, parameter)) return false;

    const returns = function.returns() orelse return false;
    if (!std.mem.eql(u8, scan.trim_ascii(returns.text(context.source)), type_word)) return false;

    const block = body orelse return false;
    var children = block.children();

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;

        if (statement.category() == .@"return") {
            const container = statement.child_first_of(.@"struct") orelse return false;
            return container_comptime_validates(context, container, name);
        }

        if (Domains.span_mentions(context, statement.span(), name)) return false;
    }

    return false;
}

fn is_comptime_parameter(context: *const Context, parameter: Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    const position = parameter.name orelse return false;
    const index = context.lexer_index_from(context.front_token(position).offset);
    if (index == 0) return false;

    const before = context.significant_before(index) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[before]), "comptime");
}

fn container_comptime_validates(context: *const Context, container: View, name: []const u8) bool {
    assert(container.span().end() <= context.source.len);
    assert(name.len > 0);

    var children = container.children();

    for (0..children.remaining) |_| {
        const member = children.next() orelse break;
        const text = scan.trim_ascii(member.text(context.source));

        if (is_comptime_block_text(text)) {
            if (!Domains.span_mentions(context, member.span(), name)) continue;
            if (std.mem.find(u8, text, "@compileError") != null) return true;
            if (scan.find_word(&.{ .haystack = text, .name = "assert" })) return true;
            if (block_calls_assertion(context, member)) return true;
        }

        if (Domains.span_mentions(context, member.span(), name)) return false;
    }

    return false;
}

fn block_calls_assertion(context: *const Context, member: View) bool {
    assert(member.span().end() <= context.source.len);
    assert(member.index() < context.front.node_count());

    for (context.front.nodes_in(.call, member.span())) |position| {
        if (Domains.is_assertion_call(context, context.view(position))) return true;
    }

    return false;
}

fn is_comptime_block_text(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const rest = std.mem.cutPrefix(u8, text, "comptime") orelse return false;
    if (rest.len == 0) return false;
    if (std.ascii.isAlphanumeric(rest[0])) return false;
    if (rest[0] == '_') return false;

    return std.mem.startsWith(u8, scan.trim_ascii(rest), "{");
}

fn forwards_a_variadic(context: *const Context, parameter: Parameter, name: u32) bool {
    assert(name < context.front.tokens().len);

    if (!parameter.variadic) return false;

    const binding = parameter_binding(context, name) orelse return false;
    const bindings = context.front.bindings();
    var references = bindings.references_of(binding);
    var forwarded: u32 = 0;

    assert(binding < bindings.count());

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (reference.is_store) return false;

        const held = context.view(reference.node);
        if (held.spread_call() == null) return false;

        forwarded += 1;
    }

    assert(forwarded <= bindings.reference_count());

    return forwarded > 0;
}

fn parameter_binding(context: *const Context, name: u32) ?u32 {
    assert(name < context.front.tokens().len);

    const bindings = context.front.bindings();
    const offset = context.front_token(name).offset;
    var candidates = context.names().bindings_at(offset);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse break;
        const binding = bindings.at(index);
        if (binding.class != .parameter) continue;
        if (binding.name.offset != offset) continue;

        assert(binding.name.length == context.front_token(name).length);

        return index;
    }

    return null;
}

fn entry_kind(context: *const Context, statement: View) ?Entry.Kind {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (is_entry_assertion(context, statement)) return .assertion;
    if (Domains.is_guard(context, statement)) return .guard;
    if (discards_a_name(context, statement)) return .discard;
    if (declares_a_name(statement)) return .declaration;

    if (js_parameters.is_javascript(context)) {
        if (js_parameters.is_entry_declaration(statement)) return .declaration;
        return null;
    }

    if (context.front.language == .zig) return .effect;
    if (context.front.language == .python) return .effect;
    return null;
}

fn declares_a_name(statement: View) bool {
    assert(statement.index() < statement.node_count());

    const category = statement.category();
    if (category == .declaration) return true;

    return switch (statement) {
        .go => statement.as_declaration() != null,
        .odin => switch (category) {
            .function, .@"struct" => true,
            else => statement.as_declaration() != null,
        },
        .javascript, .python, .rust, .zig => false,
    };
}

fn is_control_statement(statement: View) bool {
    assert(statement.index() < statement.node_count());

    return switch (statement.category()) {
        .branch, .loop => true,
        else => false,
    };
}

fn is_alternative_clause(context: *const Context, child: View) bool {
    assert(child.span().end() <= context.source.len);
    assert(child.index() < child.node_count());

    if (child.category() != .branch) return false;
    return std.mem.eql(u8, context.front_text(child.token_start()), "else");
}

fn alternative_branch(context: *const Context, child: View) ?View {
    assert(child.span().end() <= context.source.len);
    assert(child.index() < child.node_count());

    if (!follows_else(context, child)) return null;
    if (is_alternative_clause(context, child)) return null;
    if (child.category() == .branch) return child;
    if (child.category() != .block) return null;

    const lead = context.front_text(child.token_start());
    if (std.mem.eql(u8, lead, "{")) return null;

    const inner = sole_child(child) orelse return null;

    return if (inner.category() == .branch) inner else null;
}

fn follows_else(context: *const Context, child: View) bool {
    const tokens = context.front.tokens();

    assert(child.span().end() <= context.source.len);

    const start = child.token_start();

    assert(start < tokens.len);

    if (scan.word_in(&.{ "elif", "else" }, context.front_text(start))) return true;

    const before = stream.significant_previous(tokens, start) orelse return false;

    return std.mem.eql(u8, context.front_text(before), "else");
}

fn block_within(body: View) View {
    assert(body.index() < body.node_count());

    var current = body;

    for (0..2) |_| {
        if (current.category() != .block) break;

        const inner = sole_child(current) orelse break;
        if (inner.category() != .block) break;

        current = inner;
    }

    assert(current.index() >= body.index());

    return current;
}

fn sole_child(view: View) ?View {
    assert(view.index() < view.node_count());

    var children = view.children();
    const first = children.next() orelse return null;

    return if (children.next() == null) first else null;
}

fn is_entry_assertion(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (statement.category() == .branch) {
        const chain = Chain.of(context, statement) orelse return false;

        for (chain.links[0..chain.count]) |link| {
            if (!body_all_assertions(context, link.body, 0)) return false;
        }

        return true;
    }

    if (is_control_statement(statement)) {
        const loop_body = control_body(statement) orelse return false;
        if (!branch_has_no_else(context, statement)) return false;
        return body_all_assertions(context, loop_body, 0);
    }

    return is_direct_assertion(context, statement);
}

fn body_all_assertions(context: *const Context, body: View, depth: u8) bool {
    assert(body.span().end() <= context.source.len);
    assert(depth <= 2);

    if (body.category() != .block) return leaf_is_assertion(context, body, depth);

    var children = body.children();
    var count: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (!leaf_is_assertion(context, child, depth)) return false;

        count += 1;
    }

    return count > 0;
}

fn leaf_is_assertion(context: *const Context, statement: View, depth: u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(depth <= 2);

    if (is_control_statement(statement)) {
        if (depth >= 2) return false;
        if (!branch_has_no_else(context, statement)) return false;

        const body = control_body(statement) orelse return false;
        if (body.category() != .block) return is_direct_assertion(context, body);

        var children = body.children();
        var count: u32 = 0;

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (!is_direct_assertion(context, child)) return false;

            count += 1;
        }

        return count > 0;
    }

    return is_direct_assertion(context, statement);
}

fn is_direct_assertion(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (statement.category() == .@"return") return false;
    if (is_control_statement(statement)) return false;

    if (js_parameters.is_javascript(context)) {
        return js_parameters.assertion_head_index(context, statement) != null;
    }

    if (context.is_assertion(statement)) return true;
    if (Domains.is_assertion_call(context, statement)) return true;
    return Domains.is_comptime_assertion(context, statement);
}

fn branch_has_no_else(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);
    assert(is_control_statement(statement));

    const tokens = context.tokens_in(statement.span());
    var depth: u32 = 0;

    for (tokens) |token| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind != .keyword) continue;

        const text = context.text(token);
        if (std.mem.eql(u8, text, "else")) return false;
        if (std.mem.eql(u8, text, "elif")) return false;
    }

    return true;
}

fn control_body(statement: View) ?View {
    assert(is_control_statement(statement));
    assert(statement.index() < statement.node_count());

    var children_first = statement.children();
    var children_last = statement.children();
    const first = children_first.next() orelse return null;
    const last = children_last.last() orelse return null;
    if (last.index() == first.index()) return null;
    return last;
}

fn discards_a_name(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const prefix = context.grammar.discard_prefix;

    if (!context.conventions.parameter_discards_mark_unread) return false;

    assert(prefix.len > 0);

    const text = scan.trim_ascii(statement.text(context.source));

    assert(text.len <= statement.span().length);

    if (!std.mem.startsWith(u8, text, prefix)) return false;
    if (context.front.language == .python) return python_discards_names(statement);

    const name = std.mem.trimEnd(u8, text[prefix.len..], ";");
    if (name.len == 0) return false;
    return is_identifier(name);
}

fn python_discards_names(statement: View) bool {
    assert(statement == .python);
    assert(statement.index() < statement.node_count());

    const assign = statement.python.as_assign() orelse return false;
    if (assign.targets().remaining != 1) return false;

    const value = (assign.value() orelse return false).unwrap_parenthesized();

    switch (value.kind()) {
        .list, .tuple => {},
        else => return value.kind() == .name_node,
    }

    var elements = value.children();
    if (elements.remaining == 0) return false;

    for (0..elements.remaining) |_| {
        const element = elements.next() orelse break;
        if (element.unwrap_parenthesized().kind() != .name_node) return false;
    }

    return true;
}

fn collect_decorators(node: View) Decorators {
    assert(node.index() < node.node_count());

    var result: Decorators = .{ .count = 0, .items = undefined };
    var decorators = node.attributes_before();

    for (0..decorator_count_max) |_| {
        result.items[result.count] = decorators.next() orelse break;
        result.count += 1;
    }

    assert(result.count <= decorator_count_max);

    return result;
}

fn rust_alias_exempt(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    parameter: Parameter,
) bool {
    assert(parameter.span.end() <= context.source.len);
    assert(function.view.span().end() <= context.source.len);

    if (context.front.language != .rust) return false;

    const spelled = (parameter.type_of orelse return false).rust;
    const named = rust_types.resolved(context, spelled);
    if (named.node == spelled.node) return false;

    const text = scan.trim_ascii(named.text(context.source));
    if (text.len == 0) return false;
    return !rust_type_text_assertable(context, file_index, function, text);
}

fn rust_type_text_assertable(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    text: []const u8,
) bool {
    assert(context.front.language == .rust);
    assert(text.len > 0);

    if (scan.word_listed(context.conventions.boolean_type_names, text)) return false;
    if (names_an_exempt_type(context, text)) return false;
    if (names_a_function(context, function, text)) return false;
    if (file_index.has_fieldless_enum(context, text)) return false;

    for (context.conventions.parameter_exempt_prefixes) |prefix| {
        assert(prefix.len > 0);

        if (std.mem.startsWith(u8, text, prefix)) return false;
    }

    return true;
}

fn is_python_exempt_function(context: *const Context, node: View, function: Function) bool {
    assert(node.span().end() <= context.source.len);
    assert(function.view.span().end() <= context.source.len);

    if (context.front.language != .python) return false;

    if (function.name_token()) |token| {
        const name = context.front_text(token);
        if (std.mem.eql(u8, name, "__exit__")) return true;
        if (std.mem.eql(u8, name, "__aexit__")) return true;
    }

    const decorators = collect_decorators(node);

    for (decorators.items[0..decorators.count]) |decorator| {
        if (is_fixture_decorator(context, decorator)) return true;
    }

    return false;
}

fn is_fixture_decorator(context: *const Context, decorator: View) bool {
    assert(decorator.span().end() <= context.source.len);
    assert(decorator.category() == .attribute);
    assert(decorator == .python);

    const raw = decorator.python.child_first() orelse return false;
    var expression = raw.unwrap_parenthesized();

    if (expression.as_call()) |call| {
        const callee = call.callee() orelse return false;

        expression = callee.unwrap_parenthesized();
    }

    return python_decorator_path_ends_with(context, expression, "fixture");
}

fn python_decorator_path_ends_with(
    context: *const Context,
    expression: scylla.python.View,
    target: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(target.len > 0);

    var current = expression.unwrap_parenthesized();

    switch (current.kind()) {
        .name_node => {
            const token = current.token_first(.identifier) orelse return false;

            return std.mem.eql(u8, context.front_text(token), target);
        },
        .attribute => {
            const member = current.token_first(.identifier) orelse return false;
            if (!std.mem.eql(u8, context.front_text(member), target)) return false;

            current = (current.child_first() orelse return false).unwrap_parenthesized();
        },
        else => return false,
    }

    for (0..16) |_| {
        switch (current.kind()) {
            .name_node => return true,
            .attribute => {
                current = (current.child_first() orelse return false).unwrap_parenthesized();
            },
            else => return false,
        }
    }

    return false;
}

fn is_python_test_fixture(
    context: *const Context,
    options: *const struct {
        file_index: *const FileIndex,
        function: Function,
        name: []const u8,
        node: View,
    },
) bool {
    assert(options.node.span().end() <= context.source.len);
    assert(options.name.len > 0);

    if (context.front.language != .python) return false;

    const token = options.function.name_token() orelse return false;
    if (!std.mem.startsWith(u8, context.front_text(token), "test_")) return false;
    if (!pytest_collects(context, options.node)) return false;

    var current = options.node;

    for (0..python_owner_depth_max) |_| {
        const decorators = collect_decorators(current);

        for (decorators.items[0..decorators.count]) |decorator| {
            if (decorator_parametrizes(context, decorator, options.name)) return false;
        }

        const owner = current.ancestor_of(.@"struct");
        const scope = if (owner) |held| held.index() else 0;
        if (marks_parametrize(context, options.file_index, scope, options.name)) return false;

        current = owner orelse return true;
    }

    return false;
}

fn pytest_collects(context: *const Context, node: View) bool {
    assert(context.front.language == .python);
    assert(node.index() < context.front.node_count());

    if (node.enclosing_function() != null) return false;

    const file = scylla.path.file_name(context.path);
    if (file.len == 0) return true;
    if (std.mem.eql(u8, file, "tests.py")) return true;
    if (std.mem.startsWith(u8, file, "test_")) return true;
    if (std.mem.endsWith(u8, file, "_test.py")) return true;
    if (node.ancestor_of(.@"struct") == null) return false;
    return test_scope.path_holds_a_segment(context.path, &python_test_directories);
}

fn marks_parametrize(
    context: *const Context,
    file_index: *const FileIndex,
    scope: u32,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(scope < context.front.node_count());

    for (file_index.marks[0..file_index.mark_count]) |position| {
        const view = context.view(position);
        if (view.enclosing_function() != null) continue;

        const owner = view.ancestor_of(.@"struct");
        const held = if (owner) |found| found.index() else 0;
        if (held != scope) continue;
        if (value_parametrizes(context, view.python, name)) return true;
    }

    return false;
}

fn value_parametrizes(
    context: *const Context,
    declaration: scylla.python.View,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(declaration.node < declaration.node_count());

    const assign = declaration.as_assign() orelse return false;
    const value = (assign.value() orelse return false).unwrap_parenthesized();

    switch (value.kind()) {
        .list, .tuple => {},
        else => return expression_parametrizes(context, value, name),
    }

    var marks = value.children();

    for (0..marks.remaining) |_| {
        const mark = marks.next() orelse return false;
        if (expression_parametrizes(context, mark, name)) return true;
    }

    return false;
}

fn decorator_parametrizes(context: *const Context, decorator: View, name: []const u8) bool {
    assert(decorator.span().end() <= context.source.len);
    assert(decorator == .python);
    assert(name.len > 0);

    const raw = decorator.python.child_first() orelse return false;

    return expression_parametrizes(context, raw, name);
}

fn expression_parametrizes(
    context: *const Context,
    raw: scylla.python.View,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(raw.node < raw.node_count());

    const expression = raw.unwrap_parenthesized();
    const call = expression.as_call() orelse return false;
    const callee = (call.callee() orelse return false).unwrap_parenthesized();
    if (!python_decorator_path_ends_with(context, callee, "parametrize")) return false;

    const open_token = call.view.token_first(.paren_open) orelse return false;
    const open = context.lexer_index_at(context.front_token(open_token).offset) orelse return false;
    const close = context.pairs.partner_of(open) orelse return false;
    if (close <= open + 1) return false;

    const range = parametrize_argnames(
        context,
        .{ .close = close, .open = open },
    ) orelse return false;

    return argnames_contain(context, range, name);
}

fn parametrize_argnames(
    context: *const Context,
    options: struct { close: u32, open: u32 },
) ?TokenRange {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const close = options.close;
    const open = options.open;
    const group: scylla.Brackets.Range = .{ .first = open, .last = close };
    var positional_first: ?TokenRange = null;
    var cursor = open + 1;

    for (0..close - open) |_| {
        if (cursor >= close) break;

        const end = context.pairs.argument_end(cursor, group);
        const trimmed = trim_range(context, .{ .end = end, .start = cursor });

        if (trimmed) |argument| {
            if (keyword_argument_value(context, argument, "argnames")) |value| return value;

            if (positional_first == null) {
                if (!is_keyword_argument(context, argument)) positional_first = argument;
            }
        }

        if (end >= close) break;

        cursor = end + 1;
    }

    return positional_first;
}

fn is_keyword_argument(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.start + 1 >= range.end) return false;
    if (context.tokens[range.start].kind != .identifier) return false;
    return context.tokens[range.start + 1].is_punctuation(.assign);
}

fn keyword_argument_value(context: *const Context, range: TokenRange, key: []const u8) ?TokenRange {
    assert(range.start < range.end);
    assert(key.len > 0);

    if (!is_keyword_argument(context, range)) return null;
    if (!std.mem.eql(u8, context.text(context.tokens[range.start]), key)) return null;
    if (range.start + 2 >= range.end) return null;
    return trim_range(context, .{ .end = range.end, .start = range.start + 2 });
}

fn argnames_contain(context: *const Context, range: TokenRange, name: []const u8) bool {
    assert(range.start < range.end);
    assert(name.len > 0);

    for (context.tokens[range.start..range.end]) |token| {
        if (token.kind != .string) continue;

        const content = strip_python_quotes(context.text(token)) orelse continue;
        var items = std.mem.splitScalar(u8, content, ',');

        for (0..content.len + 1) |_| {
            const item = items.next() orelse break;
            if (std.mem.eql(u8, scan.trim_ascii(item), name)) return true;
        }
    }

    return false;
}

fn strip_python_quotes(raw: []const u8) ?[]const u8 {
    assert(raw.len > 0);
    assert(raw.len <= std.math.maxInt(u32));

    const quote = std.mem.findAny(u8, raw, quote_bytes) orelse return null;
    const body = raw[quote..];
    if (body.len < 2) return null;

    const triple = body.len >= 6 and body[1] == body[0] and body[2] == body[0];
    const width: usize = if (triple) 3 else 1;
    if (body.len < 2 * width) return null;
    return body[width .. body.len - width];
}

fn assertion_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    if (is_control_statement(statement)) {
        return control_assertion_covers(
            context,
            file_index,
            function,
            trivial_memo,
            statement,
            name,
        );
    }

    return leaf_assertion_covers(context, file_index, function, trivial_memo, statement, name);
}

fn unwrap_comptime_assertion(context: *const Context, statement: View) ?View {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (!Domains.is_comptime_assertion(context, statement)) return statement;

    var current = statement;

    for (0..8) |_| {
        var children = current.children();
        const child = children.next() orelse return null;
        if (child.category() == .call) return child;

        current = child;
    }

    return null;
}

fn leaf_assertion_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    const target = unwrap_comptime_assertion(context, statement) orelse return false;

    return direct_assertion_covers(context, file_index, function, trivial_memo, target, name);
}

fn inner_assertion_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    if (is_control_statement(statement)) {
        const body = control_body(statement) orelse return false;
        const outcome = body_assertions_cover(
            context,
            file_index,
            function,
            trivial_memo,
            body,
            name,
        );

        if (outcome.covered) return true;
        if (!outcome.any_nontrivial) return false;
        if (statement.category() != .branch) return false;

        return branch_condition_covers(
            context,
            file_index,
            function,
            &.{ .statement = statement, .then_body = body },
            name,
        );
    }

    return leaf_assertion_covers(context, file_index, function, trivial_memo, statement, name);
}

fn body_assertions_cover(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    body: View,
    name: []const u8,
) struct { any_nontrivial: bool, covered: bool } {
    assert(function.view.span().end() <= context.source.len);
    assert(body.span().end() <= context.source.len);
    assert(name.len > 0);

    if (body.category() != .block) {
        const covered = leaf_assertion_covers(
            context,
            file_index,
            function,
            trivial_memo,
            body,
            name,
        );

        const nontrivial = !direct_assertion_wholly_trivial(
            context,
            file_index,
            function,
            trivial_memo,
            body,
        );

        return .{ .any_nontrivial = nontrivial, .covered = covered };
    }

    var any_nontrivial = false;
    var children = body.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (leaf_assertion_covers(
            context,
            file_index,
            function,
            trivial_memo,
            child,
            name,
        )) return .{ .any_nontrivial = true, .covered = true };

        if (!direct_assertion_wholly_trivial(
            context,
            file_index,
            function,
            trivial_memo,
            child,
        )) any_nontrivial = true;
    }

    return .{ .any_nontrivial = any_nontrivial, .covered = false };
}

fn control_assertion_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(is_control_statement(statement));
    assert(name.len > 0);

    if (statement.category() == .branch) {
        return chain_covers(context, file_index, function, trivial_memo, statement, name);
    }

    const body = control_body(statement) orelse return false;
    var any_nontrivial = false;

    if (body_covers_or_nontrivial(
        context,
        file_index,
        function,
        trivial_memo,
        body,
        name,
        &any_nontrivial,
    )) return true;

    if (!any_nontrivial) return false;
    if (body.span().offset <= statement.span().offset) return false;

    const header: scylla.Span = .{
        .length = body.span().offset - statement.span().offset,
        .offset = statement.span().offset,
    };

    return Domains.span_mentions(context, header, name);
}

fn chain_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
    name: []const u8,
) bool {
    assert(statement.category() == .branch);
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const chain = Chain.of(context, statement) orelse return false;
    var any_nontrivial = false;

    for (chain.links[0..chain.count]) |link| {
        if (body_covers_or_nontrivial(
            context,
            file_index,
            function,
            trivial_memo,
            link.body,
            name,
            &any_nontrivial,
        )) return true;
    }

    if (!any_nontrivial) return false;

    for (chain.links[0..chain.count]) |link| {
        const branch = link.branch orelse continue;

        if (branch_condition_covers(
            context,
            file_index,
            function,
            &.{ .statement = branch, .then_body = link.body },
            name,
        )) return true;
    }

    return false;
}

fn body_covers_or_nontrivial(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    body: View,
    name: []const u8,
    any_nontrivial: *bool,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(body.span().end() <= context.source.len);
    assert(name.len > 0);

    if (body.category() != .block) {
        if (inner_assertion_covers(
            context,
            file_index,
            function,
            trivial_memo,
            body,
            name,
        )) return true;
        if (!assertion_wholly_trivial(context, file_index, function, trivial_memo, body)) {
            any_nontrivial.* = true;
        }

        return false;
    }

    var children = body.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (inner_assertion_covers(
            context,
            file_index,
            function,
            trivial_memo,
            child,
            name,
        )) return true;

        if (!assertion_wholly_trivial(context, file_index, function, trivial_memo, child)) {
            any_nontrivial.* = true;
        }
    }

    return false;
}

fn branch_condition_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    options: *const struct { statement: View, then_body: View },
    name: []const u8,
) bool {
    const statement = options.statement;
    const then_body = options.then_body;

    assert(function.view.span().end() <= context.source.len);
    assert(then_body.span().end() <= context.source.len);
    assert(statement.category() == .branch);
    assert(name.len > 0);

    const cond_span = branch_condition_span(&.{
        .statement = statement,
        .then_body = then_body,
    }) orelse return false;

    const start = context.lexer_index_from(cond_span.offset);
    const end = context.lexer_index_from(cond_span.end());
    if (start >= end) return false;

    if (js_parameters.is_javascript(context)) {
        return js_parameters.condition_covers(
            context,
            &file_index.js_index,
            function,
            .{ .end = end, .start = start },
            name,
        );
    }

    const peeled = peel_negation_and_parens(context, .{ .end = end, .start = start }) orelse {
        return false;
    };

    if (disjunction_truth(context, function, peeled.range) != null) return false;

    if (context.front.language == .zig) {
        if (!Domains.condition_checks_name(context, .{ .end = end, .start = start }, name)) {
            return false;
        }
    }

    return conjunction_covers(context, function, peeled.range, name);
}

fn branch_condition_span(options: *const struct { statement: View, then_body: View }) ?scylla.Span {
    const statement = options.statement;
    const then_body = options.then_body;

    assert(statement.category() == .branch);
    assert(statement.index() < statement.node_count());
    assert(then_body.index() < then_body.node_count());

    if (statement.as_statement()) |parsed| {
        if (parsed.header()) |header| return header.span();
    }

    if (then_body.span().offset <= statement.span().offset) return null;

    return .{
        .length = then_body.span().offset - statement.span().offset,
        .offset = statement.span().offset,
    };
}

fn assertion_wholly_trivial(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (statement.category() == .branch) {
        const chain = Chain.of(context, statement) orelse return true;

        for (chain.links[0..chain.count]) |link| {
            if (!body_wholly_trivial(
                context,
                file_index,
                function,
                trivial_memo,
                link.body,
            )) return false;
        }

        return true;
    }

    if (is_control_statement(statement)) {
        const body = control_body(statement) orelse return true;

        return body_wholly_trivial(context, file_index, function, trivial_memo, body);
    }

    return direct_assertion_wholly_trivial(context, file_index, function, trivial_memo, statement);
}

fn body_wholly_trivial(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    body: View,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(body.span().end() <= context.source.len);
    assert(body.index() < context.front.node_count());

    if (body.category() != .block) {
        return direct_assertion_wholly_trivial(
            context,
            file_index,
            function,
            trivial_memo,
            body,
        );
    }

    var children = body.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (!direct_assertion_wholly_trivial(
            context,
            file_index,
            function,
            trivial_memo,
            child,
        )) return false;
    }

    return true;
}

fn direct_assertion_wholly_trivial(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (js_parameters.is_javascript(context)) {
        return js_parameters.direct_assertion_is_trivial(
            context,
            &file_index.js_index,
            function,
            statement,
        );
    }

    const target = unwrap_comptime_assertion(context, statement) orelse return false;
    const head = assertion_head_index(context, target) orelse return false;
    if (support.assertion_is_trivial(context, head)) return true;
    if (trivial_assert.compares_a_term_with_itself(context, head, trivial_memo)) return true;
    if (!is_single_condition_assert(context, target, head)) return false;

    const condition = support.assert_condition(context, head) orelse return false;
    if (condition.start >= condition.end) return true;

    const peeled = peel_negation_and_parens(context, condition) orelse return false;

    return disjunction_truth(context, function, peeled.range) != null;
}

fn direct_assertion_covers(
    context: *const Context,
    file_index: *const FileIndex,
    function: Function,
    trivial_memo: *trivial_assert.Memo,
    statement: View,
    name: []const u8,
) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(function.view.index() < context.front.node_count());

    if (js_parameters.is_javascript(context)) {
        return js_parameters.direct_assertion_covers(
            context,
            &file_index.js_index,
            function,
            statement,
            name,
        );
    }

    const head = assertion_head_index(context, statement) orelse return false;
    if (support.assertion_is_trivial(context, head)) return false;
    if (trivial_assert.compares_a_term_with_itself(context, head, trivial_memo)) return false;

    if (!is_single_condition_assert(context, statement, head)) {
        const span = support.assert_non_context_span(context, head) orelse statement.span();

        return Domains.span_mentions(context, span, name);
    }

    const condition = support.assert_condition(context, head) orelse {
        return Domains.span_mentions(context, statement.span(), name);
    };
    if (condition.start >= condition.end) return false;

    const peeled = peel_negation_and_parens(context, condition) orelse return false;
    const inner = peeled.range;
    if (disjunction_truth(context, function, inner) != null) return false;

    return conjunction_covers(context, function, inner, name);
}

fn assertion_head_index(context: *const Context, statement: View) ?u32 {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    const leading = context.tokens_in(statement.span());

    if (leading.len > 0) {
        if (leading[0].is_keyword(.assert)) return context.lexer_index_at(leading[0].offset);
        if (zig_comptime_assert_head(context, leading)) |head| return head;
    }

    const call = statement.as_call() orelse call: {
        const child = statement.child_first_of(.call) orelse return null;

        break :call child.as_call() orelse return null;
    };

    const token_position = call.name_token() orelse return null;

    return context.lexer_index_at(context.front_token(token_position).offset);
}

fn zig_comptime_assert_head(context: *const Context, leading: []const Token) ?u32 {
    assert(leading.len > 0);
    assert(leading.len <= context.tokens.len);

    if (context.front.language != .zig) return null;
    if (!std.mem.eql(u8, context.text(leading[0]), "comptime")) return null;

    const next = stream.significant_next(leading, .{
        .from = 1,
        .until = @intCast(leading.len),
    }) orelse return null;

    if (!leading[next].is_keyword(.assert)) return null;
    return context.lexer_index_at(leading[next].offset);
}

fn is_single_condition_assert(context: *const Context, statement: View, head: u32) bool {
    assert(statement.span().end() <= context.source.len);
    assert(head < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const helper = assert_helper_name(context, statement, head);

    return scan.word_in(&single_condition_helpers, helper);
}

fn assert_helper_name(context: *const Context, statement: View, index: u32) []const u8 {
    assert(statement.span().end() <= context.source.len);
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.expectation_alias_target(index)) |target| return target;
    if (Domains.std_assert_helper_name(context, statement)) |target| return target;

    const keyword = context.tokens[index];
    if (index + 2 >= context.tokens.len) return context.text(keyword);
    if (!context.tokens[index + 1].is_punctuation(.dot)) return context.text(keyword);
    if (context.tokens[index + 2].kind != .identifier) return context.text(keyword);
    return context.text(context.tokens[index + 2]);
}

fn conjunction_covers(
    context: *const Context,
    function: Function,
    range: TokenRange,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(range.start < range.end);
    assert(name.len > 0);

    var depth: u32 = 0;
    var part_start = range.start;
    var covered = false;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.ampersand_double)) continue;
        if (is_unary_double_amp(context, @intCast(cursor))) continue;

        const part_end: u32 = @intCast(cursor);

        if (part_start < part_end) {
            const part: TokenRange = .{ .end = part_end, .start = part_start };
            if (conjunct_is_false(context, function, part)) return false;
            if (conjunct_covers(context, function, part, name)) covered = true;
        }

        part_start = part_end + 1;
    }

    if (part_start < range.end) {
        const tail: TokenRange = .{ .end = range.end, .start = part_start };
        if (conjunct_is_false(context, function, tail)) return false;
        if (conjunct_covers(context, function, tail, name)) covered = true;
    }

    return covered;
}

fn conjunct_is_false(context: *const Context, function: Function, part: TokenRange) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(part.start < part.end);
    assert(part.end <= context.tokens.len);

    return atom_truth(context, function, part) == false;
}

fn conjunct_covers(
    context: *const Context,
    function: Function,
    part: TokenRange,
    name: []const u8,
) bool {
    assert(part.start < part.end);
    assert(name.len > 0);

    if (atom_truth(context, function, part) != null) return false;
    if (atom_is_self_comparison(context, function, part)) return false;
    return tokens_mention(context, part, name);
}

fn tokens_mention(context: *const Context, range: TokenRange, name: []const u8) bool {
    assert(range.start <= range.end);
    assert(name.len > 0);

    if (range.start >= range.end) return false;

    const span = stream.span_of_range(context.tokens, .{
        .start = range.start,
        .until = range.end,
    });

    return Domains.span_mentions(context, span, name);
}

fn trim_range(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const start = stream.significant_next(context.tokens, .{
        .from = range.start,
        .until = range.end,
    }) orelse return null;

    var end = range.end;

    for (0..range.end - start) |_| {
        if (Token.is_significant(context.tokens[end - 1].kind)) break;

        end -= 1;
    }

    if (start >= end) return null;
    return .{ .end = end, .start = start };
}

fn peel_parens_only(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var current = trim_range(context, range) orelse return null;

    for (0..16) |_| {
        const inner = parenthesised_range(context, current) orelse break;
        current = trim_range(context, inner) orelse return null;
    }

    return current;
}

fn peel_negation_and_parens(
    context: *const Context,
    range: TokenRange,
) ?struct { negated: bool, range: TokenRange } {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var current = trim_range(context, range) orelse return null;
    var negated = false;

    for (0..current.end - current.start) |_| {
        if (context.tokens[current.start].is_punctuation(.bang)) {
            if (current.start + 1 >= current.end) return null;

            negated = !negated;
            current = trim_range(context, .{
                .end = current.end,
                .start = current.start + 1,
            }) orelse return null;

            continue;
        }

        const inner = parenthesised_range(context, current) orelse break;
        current = trim_range(context, inner) orelse return null;
    }

    return .{ .negated = negated, .range = current };
}

fn parenthesised_range(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.start + 2 >= range.end) return null;
    if (!context.tokens[range.start].is_punctuation(.paren_open)) return null;

    const partner = context.pairs.partner_of(range.start) orelse return null;
    if (partner != range.end - 1) return null;

    const inside: TokenRange = .{ .end = partner, .start = range.start + 1 };
    if (control.top_level_punctuation(context, inside, .comma) != null) return null;
    return inside;
}

fn is_unary_double_amp(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_punctuation(.ampersand_double));

    const before = context.significant_before(index) orelse return true;
    const previous = context.tokens[before];
    if (previous.kind != .punctuation) return false;
    return scan.word_in(
        &.{ "!=", ",", "<", "<=", "=", "==", ">=", "&&", "||", "(", "[", "{" },
        context.text(previous),
    );
}

fn disjunction_truth(context: *const Context, function: Function, operand: TokenRange) ?bool {
    assert(function.view.span().end() <= context.source.len);
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    var depth: u32 = 0;
    var part_start = operand.start;
    var split = false;
    var all_false = true;

    for (context.tokens[operand.start..operand.end], operand.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.bar_double)) continue;

        split = true;

        const part_end: u32 = @intCast(cursor);
        if (part_start >= part_end) return null;

        const value = conjunction_truth(
            context,
            function,
            .{ .end = part_end, .start = part_start },
        );
        if (value == true) return true;
        if (value == null) all_false = false;

        part_start = part_end + 1;
    }

    if (!split) return conjunction_truth(context, function, operand);
    if (part_start >= operand.end) return null;

    const tail = conjunction_truth(
        context,
        function,
        .{ .end = operand.end, .start = part_start },
    );
    if (tail == true) return true;

    if (tail == false) {
        if (all_false) return false;
    }

    return null;
}

fn conjunction_truth(context: *const Context, function: Function, operand: TokenRange) ?bool {
    assert(function.view.span().end() <= context.source.len);
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const peeled = peel_negation_and_parens(context, operand) orelse return null;
    const inner = peeled.range;
    const negated = peeled.negated;
    var depth: u32 = 0;
    var part_start = inner.start;
    var split = false;
    var all_true = true;

    for (context.tokens[inner.start..inner.end], inner.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.ampersand_double)) continue;
        if (is_unary_double_amp(context, @intCast(cursor))) continue;

        split = true;

        const part_end: u32 = @intCast(cursor);
        if (part_start >= part_end) return null;

        const value = atom_truth(context, function, .{ .end = part_end, .start = part_start });
        if (value == false) return false != negated;
        if (value == null) all_true = false;

        part_start = part_end + 1;
    }

    if (!split) {
        const atomic = atom_truth(context, function, inner) orelse return null;

        return atomic != negated;
    }

    if (part_start >= inner.end) return null;

    const tail = atom_truth(context, function, .{ .end = inner.end, .start = part_start });
    if (tail == false) return false != negated;

    if (tail == true) {
        if (all_true) return true != negated;
    }

    return null;
}

fn atom_truth(context: *const Context, function: Function, operand: TokenRange) ?bool {
    assert(function.view.span().end() <= context.source.len);
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const peeled = peel_negation_and_parens(context, operand) orelse return null;
    const inner = peeled.range;
    const negated = peeled.negated;

    if (literal_truth(context, inner)) |truth| return truth != negated;

    if (split_comparison(context, inner)) |comparison| {
        if (const_comparison_truth(context, comparison)) |truth| return truth != negated;
        if (bound_comparison_truth(context, function, comparison)) |truth| return truth != negated;
    }

    return null;
}

fn literal_truth(context: *const Context, range: TokenRange) ?bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.start + 1 != range.end) return null;

    const token = context.tokens[range.start];
    const text = context.text(token);

    if (context.front.language == .python) {
        if (token.kind == .number) return trivial_assert.number_truth(text);

        if (token.kind == .string) {
            const content = strip_python_quotes(text) orelse return null;

            return content.len > 0;
        }

        if (scan.word_in(&.{ "...", "Ellipsis", "True" }, text)) return true;
        if (scan.word_in(&.{ "False", "None" }, text)) return false;
        return null;
    }

    if (scan.word_in(&.{ "1", "true" }, text)) return true;
    if (scan.word_in(&.{ "0", "false" }, text)) return false;
    return null;
}

fn atom_is_self_comparison(
    context: *const Context,
    function: Function,
    operand: TokenRange,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const peeled = peel_negation_and_parens(context, operand) orelse return false;
    const inner = peeled.range;

    if (context.front.language == .python) {
        if (is_python_self_identity(context, inner)) return true;
    }

    const comparison = split_comparison(context, inner) orelse return false;
    const left = peel_parens_only(context, comparison.left) orelse return false;
    const right = peel_parens_only(context, comparison.right) orelse return false;
    if (left.start + 1 != left.end) return false;
    if (right.start + 1 != right.end) return false;

    const lhs = context.tokens[left.start];
    const rhs = context.tokens[right.start];
    if (lhs.kind != .identifier) return false;
    if (rhs.kind != .identifier) return false;

    const name = context.text(lhs);
    if (!std.mem.eql(u8, name, context.text(rhs))) return false;
    if (comparison.operator == .less) return true;
    if (comparison.operator == .greater) return true;
    return !parameter_is_float(context, function, name);
}

fn is_python_self_identity(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(context.front.language == .python);

    const count = range.end - range.start;
    if (count < 3) return false;
    if (count > 4) return false;

    const first = context.tokens[range.start];
    const last = context.tokens[range.end - 1];
    if (first.kind != .identifier) return false;
    if (last.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(first), context.text(last))) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[range.start + 1]), "is")) return false;
    if (count == 3) return true;
    return std.mem.eql(u8, context.text(context.tokens[range.start + 2]), "not");
}

fn parameter_is_float(context: *const Context, function: Function, name: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const span = parameter.type_span orelse return false;
        const raw = scan.trim_ascii(context.span_text(span));
        const resolved = if (context.front.language == .zig)
            remote_domains.resolve_type_local(context, function.view, raw)
        else
            raw;

        return scan.word_in(
            &.{ "c_longdouble", "comptime_float", "f16", "f32", "f64", "f80", "f128", "float" },
            resolved,
        );
    }

    return false;
}

fn split_comparison(context: *const Context, range: TokenRange) ?CmpSplit {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var found_at: ?u32 = null;
    var found_op: CmpOp = .equal;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.ampersand_double)) return null;
        if (token.is_punctuation(.bar_double)) return null;

        const operator = comparison_operator_of(token) orelse {
            if (is_python_comparison_word(context, token)) return null;

            continue;
        };

        if (found_at != null) return null;

        found_at = @intCast(cursor);
        found_op = operator;
    }

    const at = found_at orelse return null;
    const left = trim_range(context, .{ .end = at, .start = range.start }) orelse return null;
    const right = trim_range(context, .{ .end = range.end, .start = at + 1 }) orelse return null;

    return .{ .left = left, .operator = found_op, .right = right };
}

fn is_python_comparison_word(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .python) return false;
    if (!token.is_keyword(.other)) return false;

    const word = context.text(token);
    if (std.mem.eql(u8, word, "in")) return true;
    return std.mem.eql(u8, word, "is");
}

fn comparison_operator_of(token: Token) ?CmpOp {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.kind != .punctuation) return null;

    assert(token.length > 0);

    return switch (token.kind.punctuation) {
        .equal => .equal,
        .greater => .greater,
        .greater_equal => .greater_equal,
        .less => .less,
        .less_equal => .less_equal,
        .not_equal => .not_equal,
        else => null,
    };
}

fn const_comparison_truth(context: *const Context, comparison: CmpSplit) ?bool {
    assert(comparison.left.start < comparison.left.end);
    assert(comparison.right.start < comparison.right.end);

    const left = parse_const_int(context, comparison.left) orelse return null;
    const right = parse_const_int(context, comparison.right) orelse return null;

    return switch (comparison.operator) {
        .equal => left == right,
        .greater => left > right,
        .greater_equal => left >= right,
        .less => left < right,
        .less_equal => left <= right,
        .not_equal => left != right,
    };
}

fn parse_const_int(context: *const Context, range: TokenRange) ?i128 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_only(context, range) orelse return null;
    var negative = false;
    var token_index = inner.start;

    if (inner.start + 2 == inner.end) {
        const sign = context.text(context.tokens[inner.start]);

        if (std.mem.eql(u8, sign, "-")) {
            negative = true;
        } else if (std.mem.eql(u8, sign, "+")) {
            negative = false;
        } else {
            return null;
        }

        token_index = inner.start + 1;
    } else if (inner.start + 1 == inner.end) {
        token_index = inner.start;
    } else {
        return null;
    }

    const token = context.tokens[token_index];
    if (token.kind != .number) return null;

    const magnitude = parse_unsigned_literal(context.text(token)) orelse return null;
    const value: i128 = std.math.cast(i128, magnitude) orelse return null;

    assert(value >= 0);

    if (negative) {
        const signed_value = -value;

        assert(signed_value <= 0);

        return signed_value;
    }

    return value;
}

fn parse_unsigned_literal(text: []const u8) ?u128 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var radix: u8 = 10;
    var digits = text;

    if (text.len > 2) {
        if (text[0] == '0') {
            const maybe_radix: ?u8 = switch (text[1]) {
                'b', 'B' => 2,
                'o', 'O' => 8,
                'x', 'X' => 16,
                else => null,
            };

            if (maybe_radix) |base| {
                radix = base;
                digits = text[2..];
            }
        }
    }

    if (digits.len == 0) return null;

    var total: u128 = 0;
    var seen = false;

    for (digits) |byte| {
        if (byte == '_') continue;

        const digit = std.fmt.charToDigit(byte, radix) catch |err| switch (err) {
            error.InvalidCharacter => return null,
        };

        const shifted = std.math.mul(u128, total, radix) catch |err| switch (err) {
            error.Overflow => return null,
        };

        total = std.math.add(u128, shifted, digit) catch |err| switch (err) {
            error.Overflow => return null,
        };

        seen = true;
    }

    if (!seen) return null;
    return total;
}

fn bound_comparison_truth(context: *const Context, function: Function, comparison: CmpSplit) ?bool {
    assert(function.view.span().end() <= context.source.len);
    assert(comparison.left.start < comparison.left.end);
    assert(comparison.right.start < comparison.right.end);

    if (comparison.operator == .equal) return null;
    if (comparison.operator == .not_equal) return null;

    if (context.front.language == .python) {
        if (is_python_length(context, comparison.left)) {
            const value = parse_const_int(context, comparison.right) orelse return null;

            return non_negative_comparison(comparison.operator, value);
        }

        if (is_python_length(context, comparison.right)) {
            const value = parse_const_int(context, comparison.left) orelse return null;

            return non_negative_comparison(comparison.operator.flip(), value);
        }

        return null;
    }

    if (context.front.language != .zig) return null;

    if (zig_expression_int_specification(context, function, comparison.left)) |left_specification| {
        return zig_specification_vs_rhs(
            context,
            function,
            &left_specification,
            comparison.operator,
            comparison.right,
        );
    }

    if (zig_expression_int_specification(
        context,
        function,
        comparison.right,
    )) |right_specification| {
        return zig_specification_vs_rhs(
            context,
            function,
            &right_specification,
            comparison.operator.flip(),
            comparison.left,
        );
    }

    return null;
}

fn is_python_length(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens_only(context, range) orelse return false;
    if (inner.start + 2 >= inner.end) return false;

    const first = context.tokens[inner.start];
    if (first.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(first), "len")) return false;
    if (!context.tokens[inner.start + 1].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(inner.start + 1) orelse return false;

    return close == inner.end - 1;
}

fn non_negative_comparison(operator: CmpOp, value: i128) ?bool {
    assert(operator != .equal);
    assert(operator != .not_equal);

    return switch (operator) {
        .greater_equal => if (value <= 0) true else null,
        .less => if (value <= 0) false else null,
        .greater => if (value < 0) true else null,
        .less_equal => if (value < 0) false else null,
        .equal, .not_equal => null,
    };
}

fn zig_expression_int_specification(
    context: *const Context,
    function: Function,
    range: TokenRange,
) ?IntSpec {
    assert(context.front.language == .zig);
    assert(function.view.span().end() <= context.source.len);
    assert(range.start < range.end);

    const inner = peel_parens_only(context, range) orelse return null;
    if (is_zig_length(context, inner)) {
        return .{ .bits = null, .name = "usize", .signed = false };
    }

    if (inner.start + 1 != inner.end) return null;

    const token = context.tokens[inner.start];
    if (token.kind != .identifier) return null;

    const name = context.text(token);
    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const span = parameter.type_span orelse return null;
        const resolved = remote_domains.resolve_type_local(
            context,
            function.view,
            scan.trim_ascii(context.span_text(span)),
        );

        return parse_zig_int_specification(resolved);
    }

    return null;
}

fn is_zig_length(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.end - range.start < 3) return false;

    const last = context.tokens[range.end - 1];
    if (last.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(last), "len")) return false;
    if (!context.tokens[range.end - 2].is_punctuation(.dot)) return false;

    var depth: u32 = 0;

    for (context.tokens[range.start .. range.end - 2]) |token| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .identifier) continue;
        if (token.is_punctuation(.dot)) continue;

        const text = context.text(token);
        if (std.mem.eql(u8, text, ".*")) continue;
        if (std.mem.eql(u8, text, ".?")) continue;
        return false;
    }

    return true;
}

fn parse_zig_int_specification(text: []const u8) ?IntSpec {
    assert(text.len <= std.math.maxInt(u32));
    assert(text.len == 0 or !std.ascii.isWhitespace(text[0]));

    if (std.mem.eql(u8, text, "usize")) return .{ .bits = null, .name = text, .signed = false };
    if (std.mem.eql(u8, text, "isize")) return .{ .bits = null, .name = text, .signed = true };
    if (text.len < 2) return null;

    const signed = switch (text[0]) {
        'i' => true,
        'u' => false,
        else => return null,
    };

    const bits = std.fmt.parseInt(u16, text[1..], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    if (bits == 0) return null;
    if (bits > 128) return null;

    return .{ .bits = bits, .name = text, .signed = signed };
}

fn zig_specification_vs_rhs(
    context: *const Context,
    function: Function,
    left: *const IntSpec,
    operator: CmpOp,
    right: TokenRange,
) ?bool {
    assert(left.name.len > 0);
    assert(right.start < right.end);
    assert(operator != .equal);
    assert(operator != .not_equal);
    assert(function.view == .zig);

    if (parse_const_int(context, right)) |value| {
        return zig_specification_vs_int(left, operator, value);
    }

    if (parse_math_limit(context, function, right)) |limit| {
        return zig_specification_vs_math_limit(left, operator, &limit);
    }

    return null;
}

fn zig_specification_vs_int(
    specification: *const IntSpec,
    operator: CmpOp,
    value: i128,
) ?bool {
    assert(specification.name.len > 0);
    assert(operator != .equal);
    assert(operator != .not_equal);

    if (!specification.signed) {
        if (non_negative_comparison(operator, value)) |truth| return truth;
    }

    const bits = specification.bits orelse return null;
    if (bits > 64) return null;

    const type_min: i128 = if (specification.signed)
        -(@as(i128, 1) << @intCast(bits - 1))
    else
        0;

    const type_max: i128 = if (specification.signed)
        (@as(i128, 1) << @intCast(bits - 1)) - 1
    else
        (@as(i128, 1) << @intCast(bits)) - 1;

    return switch (operator) {
        .greater_equal => if (value <= type_min) true else if (value > type_max) false else null,
        .less => if (value <= type_min) false else if (value > type_max) true else null,
        .greater => if (value < type_min) true else if (value >= type_max) false else null,
        .less_equal => if (value < type_min) false else if (value >= type_max) true else null,
        .equal, .not_equal => null,
    };
}

fn parse_math_limit(
    context: *const Context,
    function: Function,
    range: TokenRange,
) ?MathLimit {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);
    assert(function.view.span().end() <= context.source.len);

    const whole = peel_parens_only(context, range) orelse return null;
    const raised = raised_by_a_literal(context, whole);
    const inner: TokenRange = if (raised)
        .{ .end = whole.end - 2, .start = whole.start }
    else
        whole;
    const tokens = context.tokens;

    if (inner.end - inner.start < 4) return null;

    var cursor = inner.start;

    if (tokens[cursor].kind == .identifier) {
        if (std.mem.eql(u8, context.text(tokens[cursor]), "std")) {
            if (cursor + 2 >= inner.end) return null;
            if (!tokens[cursor + 1].is_punctuation(.dot)) return null;

            cursor += 2;
        }
    }

    if (cursor + 5 >= inner.end) return null;
    if (tokens[cursor].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(tokens[cursor]), "math")) return null;
    if (!tokens[cursor + 1].is_punctuation(.dot)) return null;

    const name = context.text(tokens[cursor + 2]);
    const kind: @FieldType(MathLimit, "kind") = if (std.mem.eql(u8, name, "maxInt"))
        .max
    else if (std.mem.eql(u8, name, "minInt"))
        .min
    else
        return null;

    if (!tokens[cursor + 3].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(cursor + 3) orelse return null;
    if (close != inner.end - 1) return null;

    const argument = trim_range(context, .{ .end = close, .start = cursor + 4 }) orelse return null;
    const specification = argument_specification(context, function, argument) orelse return null;

    if (raised) {
        if (kind == .min) return null;
    }

    return .{ .kind = kind, .raised = raised, .specification = specification };
}

fn raised_by_a_literal(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.end - range.start < 6) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[range.end - 2]), "+")) return false;

    const added = parse_const_int(context, .{ .end = range.end, .start = range.end - 1 }) orelse
        return false;

    return added > 0;
}

fn argument_specification(
    context: *const Context,
    function: Function,
    argument: TokenRange,
) ?IntSpec {
    assert(argument.start < argument.end);
    assert(function.view.span().end() <= context.source.len);

    const first = context.tokens[argument.start];

    if (argument.start + 1 == argument.end) {
        const resolved = remote_domains.resolve_type_local(
            context,
            function.view,
            context.text(first),
        );

        return parse_zig_int_specification(resolved);
    }

    if (argument.end - argument.start < 4) return null;
    if (!std.mem.eql(u8, context.text(first), "@TypeOf")) return null;

    const close = context.pairs.partner_of(argument.start + 1) orelse return null;
    if (close + 1 != argument.end) return null;

    return zig_expression_int_specification(
        context,
        function,
        .{ .end = close, .start = argument.start + 2 },
    );
}

fn zig_specification_vs_math_limit(
    left: *const IntSpec,
    operator: CmpOp,
    limit: *const MathLimit,
) ?bool {
    assert(left.name.len > 0);
    assert(limit.specification.name.len > 0);
    assert(operator != .equal);
    assert(operator != .not_equal);

    const target = &limit.specification;

    switch (limit.kind) {
        .max => {
            const covers = specification_max_fits(.{ .left = left, .right = target });
            const below = specification_max_below(.{ .left = left, .right = target });
            const strict = below or (limit.raised and covers);

            return switch (operator) {
                .less_equal => if (covers) true else null,
                .greater => if (covers) false else null,
                .less => if (strict) true else null,
                .greater_equal => if (strict) false else null,
                .equal, .not_equal => null,
            };
        },
        .min => {
            const covers = specification_min_at_least(.{ .left = left, .right = target });
            const strict = specification_min_above(.{ .left = left, .right = target });

            return switch (operator) {
                .greater_equal => if (covers) true else null,
                .less => if (covers) false else null,
                .greater => if (strict) true else null,
                .less_equal => if (strict) false else null,
                .equal, .not_equal => null,
            };
        },
    }
}

fn specification_max_fits(
    options: struct { left: *const IntSpec, right: *const IntSpec },
) bool {
    const left = options.left;
    const right = options.right;

    assert(left.name.len > 0);
    assert(right.name.len > 0);

    if (std.mem.eql(u8, left.name, right.name)) return true;

    const left_bits = left.bits orelse return false;
    const right_bits = right.bits orelse return false;

    if (left.signed == right.signed) return left_bits <= right_bits;
    if (!left.signed) return left_bits < right_bits;
    return left_bits <= right_bits + 1;
}

fn specification_max_below(
    options: struct { left: *const IntSpec, right: *const IntSpec },
) bool {
    const left = options.left;
    const right = options.right;

    assert(left.name.len > 0);
    assert(right.name.len > 0);

    const left_bits = left.bits orelse return false;
    const right_bits = right.bits orelse return false;

    if (left.signed == right.signed) return left_bits < right_bits;
    if (!left.signed) return left_bits + 1 < right_bits;
    return left_bits <= right_bits;
}

fn specification_min_at_least(
    options: struct { left: *const IntSpec, right: *const IntSpec },
) bool {
    const left = options.left;
    const right = options.right;

    assert(left.name.len > 0);
    assert(right.name.len > 0);

    if (std.mem.eql(u8, left.name, right.name)) return true;
    if (!left.signed) return true;
    if (!right.signed) return false;

    const left_bits = left.bits orelse return false;
    const right_bits = right.bits orelse return false;

    return left_bits <= right_bits;
}

fn specification_min_above(
    options: struct { left: *const IntSpec, right: *const IntSpec },
) bool {
    const left = options.left;
    const right = options.right;

    assert(left.name.len > 0);
    assert(right.name.len > 0);

    if (!left.signed) return right.signed;
    if (!right.signed) return false;

    const left_bits = left.bits orelse return false;
    const right_bits = right.bits orelse return false;

    return left_bits < right_bits;
}

fn is_docstring(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const body = context.tokens_in(statement.span());

    assert(statement.parent() != null);

    if (body.len != 1) return false;

    assert(body[0].end() <= statement.span().end());

    return body[0].kind == .string;
}

pub fn expect_count(language: Language, source: []const u8, count: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(count <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != count) findings.print();

    try std.testing.expectEqual(count, findings.count());
}

fn expect_mentions(language: Language, source: []const u8, parts: []const []const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(parts.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != parts.len) findings.print();

    try std.testing.expectEqual(parts.len, findings.count());

    for (parts, 0..) |part, index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, part) != null);
    }
}

fn past_the_alias_table(
    buffer: []u8,
    comptime filler: []const u8,
    options: *const struct { head: []const u8, tail: []const u8 },
) ![]const u8 {
    comptime assert(filler.len > 0);
    assert(buffer.len > 0);
    assert(options.tail.len > 0);

    var writer: std.Io.Writer = .fixed(buffer);

    try writer.writeAll(options.head);

    for (0..callback_alias_count_max + 1) |index| {
        try writer.print(filler, .{index});
    }

    try writer.writeAll(options.tail);

    return writer.buffered();
}

test "a boolean parameter has no invalid value" {
    const source = "fn read(sector: u32, verbose: bool) {\n    assert!(sector > 0);\n\n    " ++
        "work(sector, verbose);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a function parameter has no invalid value" {
    const source = "fn read<R, F: FnOnce() -> R>(body: F) -> R {\n    body()\n}\n\n" ++
        "fn walk(wanted: impl Fn(u32) -> bool) -> bool {\n    wanted(1)\n}\n\n" ++
        "fn scan(step: &dyn Fn(u32)) {\n    step(1);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a leading union bar names no alias" {
    const source = "type Kind =\n  | \"a\"\n  | \"b\";\n\n" ++
        "function pick(kind: | \"a\" | \"b\", count: number): number {\n  return count;\n}\n";

    var findings = try testing.analyze(@This(), .typescript, source);
    defer findings.deinit();

    try std.testing.expect(findings.count() <= 1);
}

test "a parameter typed by callback aliases the file declares has no invalid value" {
    const source = "SyncHandler = typing.Callable[[Request], Response]\n" ++
        "AsyncHandler = typing.Callable[[Request], typing.Awaitable[Response]]\n\n\n" ++
        "class MockTransport:\n" ++
        "    def __init__(self, handler: SyncHandler | AsyncHandler, name: str) -> None:\n" ++
        "        self.handler = handler\n        self.name = name\n";

    try expect_mentions(.python, source, &.{"assert name at entry"});
}

test "a parameter typed by a zig callback alias the file declares has no invalid value" {
    const source = "pub const Callback = *const fn () void;\n" ++
        "const Private = *const fn (u32) void;\n" ++
        "const Count = u32;\n\n" ++
        "pub fn process(callback: Callback) void {\n    callback();\n}\n\n" ++
        "fn notify(callback: Private) void {\n    callback(1);\n}\n\n" ++
        "fn counted(count: Count) void {\n    work(count);\n}\n";

    try expect_mentions(.zig, source, &.{"count"});
}

test "an odin parameter typed by a procedure type however it is spelled has no invalid value" {
    const source = "package main\n\n" ++
        "Plain :: proc(data: rawptr, word: string)\n" ++
        "Typed :: #type proc(data: rawptr, word: string)\n" ++
        "Native :: #type proc \"c\" (data: rawptr, word: cstring)\n" ++
        "Count :: int\n\n" ++
        "with_plain :: proc(data: rawptr, call: Plain) {\n\tcall(data, \"\")\n}\n\n" ++
        "with_typed :: proc(data: rawptr, call: Typed) {\n\tcall(data, \"\")\n}\n\n" ++
        "with_native :: proc(data: rawptr, call: Native) {\n\tcall(data, \"\")\n}\n\n" ++
        "with_inline :: proc(data: rawptr, call: proc \"c\" (data: rawptr)) {\n" ++
        "\tcall(data)\n}\n\n" ++
        "counted :: proc(count: Count) -> Count {\n\treturn count + 1\n}\n";

    try expect_mentions(.odin, source, &.{
        "assert data at entry",
        "assert data at entry",
        "assert data at entry",
        "assert data at entry",
        "assert count at entry",
    });
}

test "a container whose body holds a function type is no callback alias" {
    const zig = "const Holder = struct { callback: *const fn (u32) void, count: u32 };\n" ++
        "const Plain = struct { count: u32 };\n" ++
        "const Choice = union(enum) { call: *const fn (u32) void, count: u32 };\n" ++
        "const Handler = *const fn (u32) void;\n\n" ++
        "fn run(holder: Holder) u32 {\n    return holder.count + 1;\n}\n\n" ++
        "fn walk(plain: Plain) u32 {\n    return plain.count + 1;\n}\n\n" ++
        "fn pick(choice: Choice) u32 {\n    return choice.count + 1;\n}\n\n" ++
        "fn call(handler: Handler) void {\n    handler(1);\n}\n";

    const odin = "package p\n\nHolder :: distinct struct {\n\tcallback: proc(n: int),\n" ++
        "\tcount:    int,\n}\n\nPlain :: struct {\n\tcount: int,\n}\n\n" ++
        "Handler :: proc(n: int)\n\n" ++
        "run :: proc(holder: Holder) -> int {\n\treturn holder.count + 1\n}\n\n" ++
        "walk :: proc(plain: Plain) -> int {\n\treturn plain.count + 1\n}\n\n" ++
        "call :: proc(handler: Handler, count: int) {\n\thandler(count + 1)\n}\n";

    const python = "from typing import Callable, TypedDict\n\n" ++
        "Opts = TypedDict(\"Opts\", {\"on_done\": Callable[[], None], \"count\": int})\n" ++
        "Handler = Callable[[int], None]\n\n\nclass Plain:\n    count: int\n\n\n" ++
        "def run(opts: Opts, count: int) -> int:\n    return opts[\"count\"] + count + 1\n\n\n" ++
        "def walk(plain: Plain, count: int) -> int:\n    return plain.count + count + 1\n\n\n" ++
        "def call(handler: Handler, count: int) -> None:\n    handler(count + 1)\n";

    try expect_mentions(.zig, zig, &.{
        "assert holder at entry",
        "assert plain at entry",
        "assert choice at entry",
    });

    try expect_mentions(.odin, odin, &.{
        "assert holder at entry",
        "assert plain at entry",
        "assert count at entry",
    });

    try expect_mentions(.python, python, &.{
        "assert opts, count at entry",
        "assert plain, count at entry",
        "assert count at entry",
    });
}

test "a callback marker inside a longer name marks no function" {
    const zig = "fn hash_fn(comptime T: type) type {\n    return struct { value: T };\n}\n\n" ++
        "const Hasher = hash_fn(u64);\nconst Handler = *const fn (u64) void;\n\n" ++
        "fn use(hasher: Hasher) u64 {\n    return hasher.value + 1;\n}\n\n" ++
        "fn call(handler: Handler) void {\n    handler(1);\n}\n";

    const python = "from typing import Callable\n\n\nclass CallableType:\n    count: int\n\n\n" ++
        "Wrapped = CallableType\nHandler = Callable[[int], None]\n\n\n" ++
        "def direct(item: CallableType, count: int) -> int:\n    return item.count + count + 1\n" ++
        "\n\ndef aliased(item: Wrapped, count: int) -> int:\n    return item.count + count + 1\n" ++
        "\n\ndef call(handler: Handler, count: int) -> None:\n    handler(count + 1)\n";

    try expect_mentions(.zig, zig, &.{"assert hasher at entry"});

    try expect_mentions(.python, python, &.{
        "assert item, count at entry",
        "assert item, count at entry",
        "assert count at entry",
    });
}

test "a callback marker that ends a longer name marks a function" {
    const python = "from .typing import RouteCallable, TemplateFilterCallable\n\n\n" ++
        "class CallableType:\n    pass\n\n\n" ++
        "def register(f: TemplateFilterCallable, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def route(view: RouteCallable | None, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def inspect(item: CallableType, count: int) -> int:\n    return count + 1\n";

    const typescript = "import type { MiddlewareFunction } from \"./types\";\n\n" ++
        "interface FunctionDeclaration {\n    readonly length: number;\n}\n\n" ++
        "export function use(handler: MiddlewareFunction, count: number): number {\n" ++
        "    void handler;\n    return count + 1;\n}\n\n" ++
        "export function inspect(node: FunctionDeclaration, count: number): number {\n" ++
        "    return node.length + count;\n}\n";

    try expect_mentions(.python, python, &.{
        "assert count at entry",
        "assert count at entry",
        "assert item, count at entry",
    });

    try expect_mentions(.typescript, typescript, &.{
        "assert count at entry",
        "assert node, count at entry",
    });
}

test "a name that holds a callback marker is a function type when the file calls one" {
    const python = "from .visitors import _CloneCallableType\n\n\nclass CallableType:\n" ++
        "    pass\n\n\ndef forward(clone: _CloneCallableType, count: int) -> int:\n" ++
        "    return copy_internals(clone=clone, count=count)\n\n\n" ++
        "def copy_internals(clone: _CloneCallableType, count: int) -> int:\n" ++
        "    return clone(count) + 1\n\n\n" ++
        "def defer(deferred: _CloneCallableType | None, count: int) -> int:\n" ++
        "    return count + 1\n\n\ndef inspect(item: CallableType, count: int) -> int:\n" ++
        "    return count + 1\n\n\ndef describe(item: CallableType, count: int) -> int:\n" ++
        "    return inspect(item, count)\n";

    try expect_mentions(.python, python, &.{
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
        "assert item, count at entry",
        "assert item, count at entry",
    });
}

test "a same-file callable alias reads through a quote, a wrapper, or type arguments" {
    const python = "from __future__ import annotations\n\n" ++
        "from typing import TYPE_CHECKING, Callable, Optional, TypeVar, Union\n\n" ++
        "if TYPE_CHECKING:\n    Loader = Callable[[str], bytes]\n    Rows = list[int]\n\n" ++
        "T = TypeVar(\"T\")\nFormatter = Callable[[str], str]\nHandler = Callable[[T], None]\n\n" ++
        "\ndef quoted(formatter: Optional[\"Formatter\"], count: int) -> int:\n" ++
        "    return count + 1\n\n\n" ++
        "def wrapped(formatter: Optional[Formatter], count: int) -> int:\n    return count + 1\n" ++
        "\n\ndef argued(handler: Handler[int], count: int) -> int:\n    return count + 1\n\n\n" ++
        "def checked(loader: Loader, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def united(formatter: Union[str, Formatter], count: int) -> int:\n" ++
        "    return count + 1\n\n\ndef listed(rows: Rows, count: int) -> int:\n" ++
        "    return count + 1\n";

    const typescript = "type Handler<T> = (value: T) => void;\n\n" ++
        "export function argued(handler: Handler<number>, count: number): number {\n" ++
        "    void handler;\n    return count + 1;\n}\n\n" ++
        "export function united(handler: Handler<number> | undefined, count: number): number {\n" ++
        "    void handler;\n    return count + 1;\n}\n";

    try expect_mentions(.python, python, &.{
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
        "assert rows, count at entry",
    });

    try expect_mentions(.typescript, typescript, &.{
        "assert count at entry",
        "assert count at entry",
    });
}

test "a class whose only public method is the call is a function type" {
    const python = "from typing import Protocol, TypeVar\n\nT = TypeVar(\"T\")\n\n\n" ++
        "class Comparator(Protocol):\n" ++
        "    def __call__(self, left: int, right: int) -> bool: ...\n\n\n" ++
        "class Transform(Protocol[T]):\n    def __call__(self, value: T) -> T: ...\n\n\n" ++
        "class Dependency:\n    def __call__(self, value: str) -> str:\n" ++
        "        return self._normalized(value)\n\n" ++
        "    def _normalized(self, value: str) -> str:\n        return value\n\n\n" ++
        "class Action:\n    def __call__(self, value: str) -> str:\n        return value\n\n" ++
        "    def format_usage(self) -> str:\n        return \"usage\"\n\n\nclass Settings:\n" ++
        "    def load(self, value: str) -> str:\n        return value\n\n\n" ++
        "def compared(compare: Comparator, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def transformed(transform: Transform[int], count: int) -> int:\n    return count + 1\n" ++
        "\n\ndef resolved(dependency: Dependency, count: int) -> int:\n    return count + 1\n\n" ++
        "\ndef acted(action: Action, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def configured(settings: Settings, count: int) -> int:\n    return count + 1\n";

    try expect_mentions(.python, python, &.{
        "assert value at entry",
        "assert value at entry",
        "assert value at entry",
        "assert value at entry",
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
        "assert action, count at entry",
        "assert settings, count at entry",
    });
}

test "a generic bound on a struct or class names no function type" {
    const rust = "pub struct Guard<'a, T: Send, F: Fn() -> T> {\n    pub value: &'a T,\n" ++
        "    pub create: F,\n}\n\n" ++
        "pub fn release<F: Fn() -> u32>(guard: Guard<'_, u32, F>, count: u32) -> u32 {\n" ++
        "    *guard.value + count\n}\n";

    const python = "from typing import Callable\n\n\nclass Box[T: Callable[[], int]]:\n" ++
        "    pass\n\n\ndef opened(box: Box, count: int) -> int:\n    return count + 1\n";

    const typescript = "type Listener = () => void;\n\n" ++
        "export class Store<F extends () => void> {\n    constructor(readonly listener: F) {}\n" ++
        "}\n\nexport function save(store: Store<Listener>, count: number): number {\n" ++
        "    void store;\n    return count + 1;\n}\n";

    try expect_mentions(.rust, rust, &.{"assert guard, count at entry"});
    try expect_mentions(.python, python, &.{"assert box, count at entry"});

    try expect_mentions(.typescript, typescript, &.{"assert store, count at entry"});
}

test "a parameter bounded by an async closure trait is a function value" {
    const rust = "pub fn poll<F>(f: F, key: u32) -> u32\nwhere\n    F: AsyncFn(u32) -> u32,\n{\n" ++
        "    keep(f, key)\n}\n\n" ++
        "pub fn poll_mut<F: AsyncFnMut(u32) -> u32>(f: F, key: u32) -> u32 {\n    keep(f, key)\n" ++
        "}\n\npub fn poll_once(f: impl AsyncFnOnce(u32) -> u32, key: u32) -> u32 {\n" ++
        "    keep(f, key)\n}\n\nfn keep<T>(value: T, key: u32) -> u32 {\n    drop(value);\n" ++
        "    key\n}\n";

    try expect_mentions(.rust, rust, &.{
        "assert key at entry",
        "assert key at entry",
        "assert key at entry",
        "assert value, key at entry",
    });
}

test "a slice or a map of callbacks in zig, odin, or python has values to assert" {
    const zig = "const std = @import(\"std\");\nconst Handlers = []const *const fn (u32) void;\n" ++
        "const Table = std.StringHashMap(*const fn (u32) void);\n" ++
        "const Handler = *const fn (u32) void;\n\n" ++
        "fn each(handlers: []const *const fn (u32) void) usize {\n    return handlers.len + 1;\n" ++
        "}\n\nfn maybe(handlers: ?[]const *const fn (u32) void) usize {\n" ++
        "    return handlers.?.len + 1;\n}\n\nfn aliased(handlers: Handlers) usize {\n" ++
        "    return handlers.len + 1;\n}\n\nfn keyed(entries: Table) usize {\n" ++
        "    return entries.count() + 1;\n}\n\nfn call(handler: Handler) void {\n" ++
        "    handler(1);\n}\n";

    const odin = "package p\n\nHandlers :: []proc(n: int)\n\nTable :: map[string]proc(n: int)\n" ++
        "\nHandler :: proc(n: int)\n\neach :: proc(handlers: []proc(n: int)) -> int {\n" ++
        "\treturn len(handlers) + 1\n}\n\n" ++
        "keyed :: proc(entries: map[string]proc(n: int)) -> int {\n\treturn len(entries) + 1\n" ++
        "}\n\naliased :: proc(handlers: Handlers) -> int {\n\treturn len(handlers) + 1\n}\n\n" ++
        "table :: proc(entries: Table) -> int {\n\treturn len(entries) + 1\n}\n\n" ++
        "call :: proc(handler: Handler, count: int) {\n\thandler(count + 1)\n}\n";

    const python = "from typing import Callable, Dict, List, Sequence\n\n" ++
        "Handlers = list[Callable[[int], None]]\nTable = dict[str, Callable[[int], None]]\n" ++
        "Handler = Callable[[int], None]\n\n\n" ++
        "def each(handlers: list[Callable[[int], None]], count: int) -> int:\n" ++
        "    return len(handlers) + count + 1\n\n\n" ++
        "def keyed(entries: dict[str, Callable[[int], None]], count: int) -> int:\n" ++
        "    return len(entries) + count + 1\n\n\ndef typed(\n" ++
        "    entries: Dict[str, Callable[[], None]],\n    items: List[Callable[[], None]],\n" ++
        ") -> int:\n    return len(entries) + len(items) + 1\n\n\n" ++
        "def ordered(items: Sequence[Callable[[], None]], count: int) -> int:\n" ++
        "    return len(items) + count + 1\n\n\n" ++
        "def aliased(handlers: Handlers, entries: Table, count: int) -> int:\n" ++
        "    return len(handlers) + len(entries) + count + 1\n\n\n" ++
        "def call(handler: Handler, count: int) -> None:\n    handler(count + 1)\n";

    try expect_mentions(.zig, zig, &.{
        "assert handlers at entry",
        "assert handlers at entry",
        "assert handlers at entry",
        "assert entries at entry",
    });

    try expect_mentions(.odin, odin, &.{
        "assert handlers at entry",
        "assert entries at entry",
        "assert handlers at entry",
        "assert entries at entry",
        "assert count at entry",
    });

    try expect_mentions(.python, python, &.{
        "assert handlers, count at entry",
        "assert entries, count at entry",
        "assert entries, items at entry",
        "assert items, count at entry",
        "assert handlers, entries, count at entry",
        "assert count at entry",
    });
}

test "a slice or a map of callbacks in go, rust, or typescript has values to assert" {
    const go = "package p\n\nfunc each(handlers []func(int)) int {\n\treturn len(handlers) + 1\n" ++
        "}\n\nfunc keyed(entries map[string]func(int)) int {\n\treturn len(entries) + 1\n}\n\n" ++
        "func call(handler func(int), count int) {\n\thandler(count + 1)\n}\n";

    const rust = "pub fn owned(handlers: Vec<fn(u32)>) -> usize {\n    handlers.len() + 1\n}\n\n" ++
        "pub fn call(handler: fn(u32), count: u32) {\n    handler(count + 1);\n}\n";

    const typescript = "function each(handlers: Array<() => void>): number {\n" ++
        "    return handlers.length + 1;\n}\n\n" ++
        "function postfix(handlers: (() => void)[]): number {\n    return handlers.length + 1;\n" ++
        "}\n\nfunction make(build: () => string[], count: number): number {\n" ++
        "    return build().length + count + 1;\n}\n";

    try expect_mentions(.go, go, &.{
        "assert handlers at entry",
        "assert entries at entry",
        "assert count at entry",
    });

    try expect_mentions(.rust, rust, &.{ "assert handlers at entry", "assert count at entry" });

    try expect_mentions(.typescript, typescript, &.{
        "assert handlers at entry",
        "assert handlers at entry",
        "assert count at entry",
    });
}

test "a go, rust, or typescript alias of a function type has no invalid value" {
    const go = "package p\n\ntype Handler func(int)\n\ntype Handlers []func(int)\n\n" ++
        "type Table map[string]func(int)\n\nfunc store(handler Handler, count int) int {\n" ++
        "\tkeep(handler)\n\treturn count + 1\n}\n\n" ++
        "func each(handlers Handlers, entries Table) int {\n" ++
        "\treturn len(handlers) + len(entries) + 1\n}\n\nfunc keep(handler Handler) {\n" ++
        "\t_ = handler\n}\n";

    const rust = "pub type Handler = fn(u32);\npub type Handlers = Vec<fn(u32)>;\n\n" ++
        "pub fn store(handler: Handler, count: u32) -> u32 {\n    keep(handler);\n" ++
        "    count + 1\n}\n\npub fn each(handlers: Handlers) -> usize {\n" ++
        "    handlers.len() + 1\n}\n\nfn keep(handler: Handler) {\n    let _ = handler;\n}\n";

    const typescript = "type Handler = (value: number) => void;\n" ++
        "type Handlers = Array<() => void>;\n\n" ++
        "function store(handler: Handler, count: number): number {\n    keep(handler);\n" ++
        "    return count + 1;\n}\n\nfunction each(handlers: Handlers): number {\n" ++
        "    return handlers.length + 1;\n}\n\nfunction keep(handler: Handler): void {\n" ++
        "    void handler;\n}\n";

    const exported = "export type Handler = (value: number) => void;\n" ++
        "export type Handlers = Array<() => void>;\n\n" ++
        "export function store(handler: Handler, count: number): number {\n    keep(handler);\n" ++
        "    return count + 1;\n}\n\nexport function each(handlers: Handlers): number {\n" ++
        "    return handlers.length + 1;\n}\n\nfunction keep(handler: Handler): void {\n" ++
        "    void handler;\n}\n";

    try expect_mentions(.go, go, &.{
        "assert count at entry",
        "assert handlers, entries at entry",
    });

    try expect_mentions(.rust, rust, &.{ "assert count at entry", "assert handlers at entry" });

    try expect_mentions(.typescript, typescript, &.{
        "assert count at entry",
        "assert handlers at entry",
    });

    try expect_mentions(.typescript, exported, &.{
        "assert count at entry",
        "assert handlers at entry",
    });
}

test "an exported value that shares a type's name aliases no function" {
    const shared = "export interface Handler {\n    readonly name: string;\n}\n\n" ++
        "function make(name: string, initialize: (handler: Handler) => void): Handler {\n" ++
        "    const handler: Handler = { name };\n    initialize(handler);\n    return handler;\n" ++
        "}\n\nexport const Handler = make(\"Handler\", (handler: Handler): void => {\n" ++
        "    void handler;\n});\n\n" ++
        "export function store(handler: Handler, count: number): number {\n" ++
        "    return handler.name.length + count;\n}\n";

    try expect_mentions(.typescript, shared, &.{
        "assert name at entry",
        "assert handler, count at entry",
    });
}

test "a union of a container and a callback reads alike in any order" {
    const python = "from typing import Callable, Optional, Sequence, Union\n\n\ndef first(\n" ++
        "    rows: Sequence[int] | int | Callable[[int], bool] | None,\n    count: int,\n" ++
        ") -> int:\n    return count + 1\n\n\ndef last(\n" ++
        "    rows: int | Callable[[int], bool] | Sequence[int] | None,\n    count: int,\n" ++
        ") -> int:\n    return count + 1\n\n\n" ++
        "def wrapped(rows: Optional[Sequence[Callable[[int], bool]]], count: int) -> int:\n" ++
        "    return count + 1\n\n\n" ++
        "def spelled(rows: Union[Sequence[int], Callable[[int], bool]], count: int) -> int:\n" ++
        "    return count + 1\n";

    const typescript = "export function either(handler: Array<number> | (() => void), count: num" ++
        "ber): number {\n    void handler;\n    return count + 1;\n}\n\n" ++
        "export function later(handlers: undefined | Array<() => void>, count: number): number {" ++
        "\n    return (handlers?.length ?? 0) + count;\n}\n";

    const rust = "pub fn maybe(handlers: Option<Vec<fn(u32)>>, count: u32) -> u32 {\n" ++
        "    handlers.map_or(0, |list| list.len() as u32) + count\n}\n\n" ++
        "pub fn single(handler: Option<fn(u32)>, count: u32) -> u32 {\n" ++
        "    if let Some(call) = handler {\n        call(count);\n    }\n    count + 1\n}\n";

    try expect_mentions(.python, python, &.{
        "assert count at entry",
        "assert count at entry",
        "assert rows, count at entry",
        "assert count at entry",
    });

    try expect_mentions(.typescript, typescript, &.{
        "assert count at entry",
        "assert handlers, count at entry",
    });

    try expect_mentions(.rust, rust, &.{
        "assert handlers, count at entry",
        "assert count at entry",
    });
}

test "an alias past the table's capacity reads as the table reads it" {
    const zig_tail = "const Handler = *const fn (u32) void;\n" ++
        "const Handlers = []const *const fn (u32) void;\n\n" ++
        "fn call(handler: Handler) void {\n    handler(1);\n}\n\n" ++
        "fn each(handlers: Handlers) usize {\n    return handlers.len + 1;\n}\n";

    const go_tail = "type Handler func(int)\n\ntype Handlers []func(int)\n\n" ++
        "func store(handler Handler, count int) int {\n" ++
        "\tkeep(handler)\n\treturn count + 1\n}\n\n" ++
        "func each(handlers Handlers) int {\n\treturn len(handlers) + 1\n}\n\n" ++
        "func keep(handler Handler) {\n\t_ = handler\n}\n";

    var zig_buffer: [8192]u8 = undefined;
    var go_buffer: [8192]u8 = undefined;

    const zig = try past_the_alias_table(&zig_buffer, "const Filler{d} = *const fn () void;\n", &.{
        .head = "",
        .tail = zig_tail,
    });

    const go = try past_the_alias_table(&go_buffer, "type Filler{d} func()\n\n", &.{
        .head = "package p\n\n",
        .tail = go_tail,
    });

    const go_parts = [_][]const u8{ "assert count at entry", "assert handlers at entry" };

    try expect_mentions(.zig, zig_tail, &.{"assert handlers at entry"});
    try expect_mentions(.zig, zig, &.{"assert handlers at entry"});
    try expect_mentions(.go, "package p\n\n" ++ go_tail, &go_parts);
    try expect_mentions(.go, go, &go_parts);
}

test "a fieldless enum parameter declared in the file has no invalid value" {
    const source = "enum Kind {\n    Bullet,\n    Ordered,\n}\n\nenum Held {\n    " ++
        "Some(u32),\n    None,\n}\n\nfn mark(kind: Kind) {\n    work(kind);\n}\n\nfn " ++
        "hold(held: Held) {\n    work(held);\n}\n\nfn far(state: TaskState) {\n    " ++
        "work(state);\n}\n";

    try expect_mentions(.rust, source, &.{ "held", "state" });
}

test "a framework request type has no invalid value" {
    const source = "def show(request: HttpRequest, count: int) -> int:\n" ++
        "    return count * 2\n\n\ndef wrapped(request: django.http.HttpRequest) -> None:\n" ++
        "    work(request)\n";

    try expect_mentions(.python, source, &.{"assert count at entry"});
}

test "a class the file derives from a request type has no invalid value" {
    const source = "class CompanyRequest(HttpRequest):\n    pass\n\n\nclass SaveRequest:\n" ++
        "    pass\n\n\ndef show(request: CompanyRequest) -> None:\n    work(request)\n\n\n" ++
        "def save(request: SaveRequest) -> None:\n    work(request)\n";

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    const save = std.mem.find(u8, source, "def save").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(findings.span(0).offset > save);
}

test "a type the configuration names has no invalid value" {
    const source = "def show(request: CompanyRequest, payload: SaveRequest) -> None:\n" ++
        "    work(request, payload)\n";

    const spans = [_]scylla.Span{.{ .offset = 0, .length = 14 }};
    var settings = testing.settings;

    settings.parameter_exempt_types = .{ .bytes = "CompanyRequest", .spans = &spans };

    var findings = try testing.analyze_settled(@This(), .python, source, &settings);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert payload at") != null);
    try expect_mentions(.python, source, &.{"assert request, payload at entry"});
}

test "a variadic spread whole into a call is the callee's to check" {
    const python = "class View:\n    def get(self, request: HttpRequest, *args, **kwargs):\n" ++
        "        return super().get(request, *args, **kwargs)\n";

    const javascript = "function run(...rest) {\n  return work(...rest);\n}\n";
    const go = "package main\n\nfunc run(rest ...int) int {\n\treturn work(rest...)\n}\n";
    const odin = "package main\n\nrun :: proc(rest: ..int) {\n\twork(..rest)\n}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .odin, odin);
}

test "a variadic the function reads, rebinds, or passes whole is reported" {
    const read = "def get(*args, **kwargs):\n    first = args[0]\n" ++
        "    return work(first, *args, **kwargs)\n";

    const rebound = "def get(*args):\n    args = list(args)\n    return work(*args)\n";
    const whole = "def get(*args):\n    return work(args)\n";
    const indexed = "package main\n\nfunc run(rest ...int) int {\n\treturn rest[0]\n}\n";

    try expect_mentions(.python, read, &.{"assert args at entry"});
    try expect_mentions(.python, rebound, &.{"assert args at entry"});
    try expect_mentions(.python, whole, &.{"assert args at entry"});
    try expect_mentions(.go, indexed, &.{"rest"});
}

test "a python keyword variadic is always a dict and is exempt however it is used" {
    const unmentioned = "def ensure(**kwargs):\n    work()\n";
    const read = "def get(**kwargs):\n    return kwargs[\"pk\"]\n";
    const annotated = "def get(**options: object):\n    return options[\"pk\"]\n";
    const rebound = "def get(**kwargs):\n    kwargs = dict(kwargs)\n    return kwargs\n";
    const spaced = "def get(** kwargs):\n    return kwargs\n";
    const method = "class View:\n    def get(self, **kwargs):\n        return kwargs\n";

    try testing.expect_quiet(@This(), .python, unmentioned);
    try testing.expect_quiet(@This(), .python, read);
    try testing.expect_quiet(@This(), .python, annotated);
    try testing.expect_quiet(@This(), .python, rebound);
    try testing.expect_quiet(@This(), .python, spaced);
    try testing.expect_quiet(@This(), .python, method);
}

test "the keyword variadic exemption reaches no other parameter or language" {
    const named = "def get(count, **kwargs):\n    return work(count, kwargs)\n";
    const positional = "def get(*args, **kwargs):\n    return work(args, kwargs)\n";
    const named_keyword_arguments = "def get(kwargs):\n    return work(kwargs)\n";
    const javascript = "function run(...rest) {\n  return rest[0];\n}\n";

    try expect_mentions(.python, named, &.{"assert count at entry"});
    try expect_mentions(.python, positional, &.{"assert args at entry"});
    try expect_mentions(.python, named_keyword_arguments, &.{"assert kwargs at entry"});
    try expect_mentions(.javascript, javascript, &.{"rest"});
}

test "a named parameter forwarded to a call is still reported" {
    try expect_mentions(.python, "def show(count):\n    work(count)\n", &.{"count"});
}

test "an unasserted parameter is reported" {
    try expect_mentions(.rust, "fn read(sector: u32) {\n    work(sector);\n}\n", &.{"sector"});
}

test "an asserted parameter is quiet" {
    const source = "fn read(sector: u32) {\n    assert!(sector > 0);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a receiver is not a parameter" {
    try testing.expect_quiet(@This(), .python, "def read(self):\n    return 1\n");
}

test "every missing parameter is named once" {
    const source = "fn read(sector: u32, count: u32) {\n    work(sector);\n}\n";

    try expect_mentions(.rust, source, &.{"sector, count"});
}

test "an assertion past the entry window does not count" {
    const source = "fn read(sector: u32) {\n    work(sector);\n    assert!(sector > 0);\n}\n";

    try expect_count(.rust, source, 1);
}

test "an assertion after a docstring still counts" {
    const source = "def read(sector):\n    \"\"\"Read it.\"\"\"\n    assert sector > 0\n" ++
        "return sector\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a parameter of any type can hold an invalid value" {
    try expect_mentions(.rust, "fn read(reader: Reader) {\n    work(reader);\n}\n", &.{"reader"});
}

test "a reference the language proves is exempt" {
    const rust = "fn read(sector: &mut u32, held: &Reader) {\n    work(sector, held);\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);

    const zig = "fn read(held: *Reader, other: *const u32) void {\n    work(held, other);\n}\n";

    try testing.expect_quiet(@This(), .zig, zig);
}

test "a zig slice or optional pointer is reported" {
    const source = "fn read(bytes: []const u8, held: ?*Reader) void {\n    work(bytes, " ++
        "held);\n}\n";

    try expect_mentions(.zig, source, &.{"bytes, held"});
}

test "a type parameter is exempt" {
    const source = "fn Read(comptime T: type, count: usize) type {\n    work(count);\n}\n";
    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "count") != null);
    try std.testing.expect(std.mem.findScalar(u8, findings.message(0), 'T') == null);
}

test "a go parameter is gated by name alone" {
    try expect_count(.go, "func read(reader int) {\n\twork(reader)\n}\n", 1);
}

test "a go pointer can be nil and is reported" {
    try expect_count(.go, "func read(reader *Reader) {\n\twork(reader)\n}\n", 1);
}

test "a python parameter without an annotation is reported" {
    try expect_count(.python, "def read(reader):\n    return reader\n", 1);
}

test "an arrow function bound to a name asserts its parameters" {
    const source = "const read = (sector) => {\n    return sector * 2;\n};\n";

    try expect_count(.javascript, source, 1);

    const asserted = "const read = (sector) => {\n    assert(sector > 0);\n\n    return " ++
        "sector * 2;\n};\n";

    try testing.expect_quiet(@This(), .javascript, asserted);
}

test "a zig expectation is an assertion" {
    const source =
        "fn read(sector: u32) void {\n    try std.testing.expectEqual(true, sector > 0);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig expectation called through a file alias is an assertion" {
    const source = "const expect = std.testing.expect;\n\nfn check(sector: u32) !void {\n" ++
        "    try expect(sector > 0);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a python assertion helper is an assertion" {
    const source = "def read(self, sector):\n    self.assertGreater(sector, 0)\n    " ++
        "assert_equal(sector, sector)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a declaration that ends in a semicolon carries no body and is exempt" {
    try testing.expect_quiet(@This(), .rust, "trait R {\n    fn read(sector: u32);\n}\n");
    try expect_count(.go, "func read(sector int)\n", 1);
}

test "a python stub whose body is an ellipsis carries none and is exempt" {
    const source = "class Reader(Protocol):\n    def read(self, sector: int) -> list: ...\n\n" ++
        "    def seek(self, sector: int) -> None:\n        ...\n\n\n" ++
        "def walk(sector: int) -> None:\n    work(sector)\n";

    try expect_mentions(.python, source, &.{"sector"});
    try expect_count(.python, source, 1);
}

test "an odin procedure whose body is three dashes carries none and is exempt" {
    const source = "package p\n\nforeign import lib \"system:c\"\n\nforeign lib {\n" ++
        "\twrite :: proc(fd: i32, data: rawptr, count: uint) -> int ---\n}\n\n" ++
        "copy :: proc(target: rawptr, count: uint) {\n\tassert(target != nil)\n}\n";

    try expect_mentions(.odin, source, &.{"count"});
}

test "a comment before the first statement does not end the entry window" {
    const rust = "fn read(sector: u32) {\n    // note\n    assert!(sector > 0);\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .python, "def f(v):  # note\n    assert v > 0\n");
}

test "a comment before the block is outside it" {
    const source = "fn read(sector: u32) /* note */ {\n    assert!(sector > 0);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a one token statement is not a docstring" {
    try expect_count(.python, "def read(sector: int):\n    sector\n    assert sector > 0\n", 1);

    const quiet = "def read(sector: int):\n    \"\"\"doc\"\"\"\n    assert sector > 0\n";

    try testing.expect_quiet(@This(), .python, quiet);
}

test "one missing name is written without a separator" {
    const source = "fn read(sector: u32) {\n    work(sector);\n}\n";

    try testing.expect_findings(@This(), .rust, source, &.{
        "the function does not assert sector at entry",
    });
}

test "an allocator, an io, or a void parameter carries no value to check" {
    const source = "fn read(gpa: std.mem.Allocator, arena: Allocator, io: std.Io, " ++
        "context: void, count: u32) void {\n    assert(count > 0);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig discard at entry marks a parameter the body never reads" {
    const source = "fn apply(count: u32, key: []const u8, value: u32) u32 {\n" ++
        "    _ = key;\n    assert(count > 0);\n    assert(value > 0);\n\n" ++
        "    return count + value;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a python discard at entry marks a parameter the body never reads" {
    const discarded = "def authenticate(self, request: Payload, **kwargs: object) -> None:\n" ++
        "    _ = request\n    _ = kwargs\n";

    const late = "def apply(count):\n    work(count + 1)\n    _ = count\n";

    try testing.expect_quiet(@This(), .python, discarded);
    try expect_mentions(.python, late, &.{"assert count at entry"});
}

test "a parameter the body never mentions still needs its discard" {
    const bare = "def ensure(sender, connection, *args):\n    _ = sender\n" ++
        "    connection.close()\n";

    const discarded = "def ensure(sender, connection, *args):\n    _ = sender\n" ++
        "    _ = args\n    connection.close()\n";

    const go = "package main\n\nfunc ensure(count int) {\n\t_ = count\n}\n";

    try expect_mentions(.python, bare, &.{"assert connection, args at entry"});
    try expect_mentions(.python, discarded, &.{"assert connection at entry"});
    try expect_mentions(.go, go, &.{"count"});
}

test "an assertion after a declaration that does not read the parameter is at entry" {
    const unrelated = "fn around(pairs: *const Pairs, open: u32, index: u32) u32 {\n" ++
        "    const tokens = pairs.tokens;\n\n    assert(open <= index);\n\n" ++
        "    return tokens[open];\n}\n";

    const used = "fn around(open: u32, index: u32) u32 {\n    const first = open + 1;\n\n" ++
        "    assert(open <= index);\n\n    return first;\n}\n";

    try testing.expect_quiet(@This(), .zig, unrelated);

    try testing.expect_findings(@This(), .zig, used, &.{
        "the function does not assert open at entry",
    });
}

test "TIGER-1756 a short declaration that does not read the parameter leaves the window open" {
    const go =
        \\package p
        \\
        \\func inferred(value int) int {
        \\    base := 2
        \\    first, second := two()
        \\    twice := func(x int) int { assert(x > 0); return x * 2 }
        \\    assert(value >= 0)
        \\    return twice(value) + base + first + second
        \\}
        \\
        \\func guarded(value int) int {
        \\    base := 2
        \\    if value < 0 { panic("negative") }
        \\    return value + base
        \\}
        \\
        \\func reads(value int) int {
        \\    base := value + 2
        \\    assert(value >= 0)
        \\    return value + base
        \\}
        \\
        \\func rewritten(value int) int {
        \\    value, other := two()
        \\    assert(value >= 0)
        \\    return value + other
        \\}
        \\
        \\func assigned(value int) int {
        \\    var base int
        \\    base = 2
        \\    assert(value >= 0)
        \\    return value + base
        \\}
        \\
        \\func counted(value int) int {
        \\    base := 1
        \\    base++
        \\    assert(value >= 0)
        \\    return value + base
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\inferred :: proc(value: int) -> int {
        \\    base := 2
        \\    first, second := two()
        \\    assert(value >= 0)
        \\    return value + base + first + second
        \\}
        \\
        \\nested :: proc(value: int) -> int {
        \\    Point :: struct { x: int }
        \\    Mode :: enum { A, B }
        \\    Either :: union { int, f32 }
        \\    Flags :: bit_field u8 { low: u8 | 4, high: u8 | 4 }
        \\    Count :: distinct int
        \\    twice :: proc(x: int) -> int { assert(x > 0); return x * 2 }
        \\    group :: proc { twice }
        \\    @(static) counter := 3
        \\    if value < 0 { panic("negative") }
        \\    return group(value) + counter
        \\}
        \\
        \\reads :: proc(value: int) -> int {
        \\    base := value + 2
        \\    assert(value >= 0)
        \\    return value + base
        \\}
        \\
        \\nested_reads :: proc(value: int) -> int {
        \\    Row :: struct { cells: [size_of(value)]int }
        \\    assert(value >= 0)
        \\    return value + size_of(Row)
        \\}
        \\
        \\updated :: proc(value: int) -> int {
        \\    base := 1
        \\    base += 2
        \\    assert(value >= 0)
        \\    return value + base
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go, &.{
        .{ 17, 11 },
        .{ 23, 15 },
        .{ 29, 14 },
        .{ 36, 13 },
    });
    try testing.expect_anchors(@This(), .odin, odin, &.{ .{ 23, 14 }, .{ 29, 21 }, .{ 35, 16 } });
}

test "a zig enum with methods has no invalid value and a tagged union has a payload" {
    const source = "const Kind = enum(u8) {\n    bullet,\n    ordered,\n\n" ++
        "    pub fn index(kind: Kind) u32 {\n        return @" ++
        "intFromEnum(kind);\n    }\n};\n\n" ++
        "const Held = union(enum) {\n    count: u32,\n    none,\n};\n\n" ++
        "const Open = enum(u8) {\n    bullet,\n    _,\n};\n\n" ++
        "fn mark(kind: Kind) void {\n    work(kind);\n}\n\n" ++
        "fn hold(held: Held) void {\n    work(held);\n}\n\n" ++
        "fn open(value: Open) void {\n    work(value);\n}\n";

    try expect_mentions(.zig, source, &.{ "held", "value" });
}

test "an error union parameter is reported" {
    const source = "fn read(sector: anyerror!u32) void {\n    work(sector);\n}\n";

    try expect_mentions(.zig, source, &.{"sector"});
}

test "recoverable bounds checks validate slices before copying" {
    const source = "fn write(source: []const u8) error{Full}!void {\n" ++
        "    if (source.len > 16) return error.Full;\n    copy(source);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a compile error guard validates a comptime parameter at entry" {
    const source = "fn Ring(comptime capacity: u32) type {\n" ++
        "    if (capacity == 0) {\n        @compileError(\"empty\");\n    }\n\n" ++
        "    return [capacity]u8;\n}\n" ++
        "fn Line(comptime width: u32) type {\n" ++
        "    if (width > 64) @compileError(\"wide\");\n\n    return [width]u8;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a parameter named only in a compile error message is not asserted" {
    const source = "fn require(comptime scope: type, comptime name: []const u8, " ++
        "comptime label: []const u8) void {\n" ++
        "    if (!@hasDecl(scope, name)) {\n" ++
        "        @compileError(\"missing \" ++ label ++ \" \" ++ name);\n    }\n}\n";

    try expect_mentions(.zig, source, &.{"label"});
}

test "a compile error branch that also does work is not a guard" {
    const source = "fn Ring(comptime capacity: u32) type {\n" ++
        "    if (capacity == 0) {\n        @compileError(\"empty\");\n        work(capacity);\n" ++
        "    }\n\n    return [capacity]u8;\n}\n";

    try expect_mentions(.zig, source, &.{"capacity"});
}

test "a guard returning a member of the function's named error set validates" {
    const source = "fn write(source: []const u8) Error!void {\n" ++
        "    if (source.len > 16) return Error.Full;\n    copy(source);\n}\n" ++
        "fn send(source: []const u8) (Error || Other)!void {\n" ++
        "    if (source.len > 16) {\n        return Other.Full;\n    }\n\n    copy(source);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a guard returning a member of an error set the file declares validates" {
    const source = "const Failure = error{Full};\n\n" ++
        "fn write(source: []const u8) !void {\n" ++
        "    if (source.len > 16) return Failure.Full;\n    copy(source);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "returning a member of a set that is not an error set is not a guard" {
    const source = "const Mode = enum { off, on };\n\n" ++
        "fn pick(source: []const u8) Mode {\n" ++
        "    if (source.len > 16) return Mode.off;\n    copy(source);\n\n    return .on;\n}\n";

    try expect_mentions(.zig, source, &.{"source"});
}

test "a postcondition on state the function wrote is not a late contract" {
    const source = "const Selection = struct {\n    count: u8,\n};\n\n" ++
        "fn count_set(selection: *Selection, count: u8) void {\n" ++
        "    selection.count = count;\n\n    assert(selection.count == count);\n}\n\n" ++
        "fn count_checked(selection: *Selection, count: u8) void {\n" ++
        "    selection.count = count;\n\n    assert(count < 16);\n}\n";

    try expect_mentions(.zig, source, &.{"assert count at entry"});
}

test "a guard after a use remains too late" {
    const source = "fn write(source: []const u8) error{Full}!void {\n" ++
        "    copy(source);\n    if (source.len > 16) return error.Full;\n}\n";

    try expect_mentions(.zig, source, &.{"source"});
}

test "a python raise guard validates a parameter at entry" {
    const source = "def read(sector):\n    if sector <= 0:\n" ++
        "        raise ValueError('sector')\n\n    return sector\n" ++
        "def write(sector):\n    if sector <= 0: raise ValueError('sector')\n    return sector\n" ++
        "def send(sector):\n    if sector <= 0:\n        message = f'bad {sector}'\n" ++
        "        raise ValueError(message)\n\n    return sector\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python raise guard asserts only the names its condition mentions" {
    const source = "def read(sector, label):\n    if sector <= 0:\n" ++
        "        raise ValueError(label)\n\n    return sector\n";

    try expect_mentions(.python, source, &.{"label"});
}

test "a python branch that also does work or carries an else is not a guard" {
    const source = "def read(sector):\n    if sector <= 0:\n        log(sector)\n" ++
        "        raise ValueError('sector')\n\n    return sector\n" ++
        "def write(sector):\n    if sector <= 0:\n        raise ValueError('sector')\n" ++
        "    else:\n        sector = 1\n\n    return sector\n";

    try expect_mentions(.python, source, &.{ "sector", "sector" });
}

test "a python nested raise guard validates an optional parameter at entry" {
    const source = "def read(sector, label):\n    if sector is not None:\n" ++
        "        if sector <= 0:\n            raise ValueError('sector')\n\n" ++
        "    if label is not None:\n        if not label:\n" ++
        "            message = f'bad {label}'\n            raise ValueError(message)\n\n" ++
        "    return sector\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python nested branch that handles the inner case is not a guard" {
    const source = "def read(sector):\n    if sector is not None:\n" ++
        "        if sector <= 0:\n            raise ValueError('sector')\n" ++
        "        else:\n            sector = 1\n\n    return sector\n" ++
        "def write(sector):\n    if sector is not None:\n" ++
        "        if sector <= 0:\n            raise ValueError('sector')\n" ++
        "        log(sector)\n\n    return sector\n";

    try expect_mentions(.python, source, &.{ "sector", "sector" });
}

test "a python raise guard after a use remains too late" {
    const source = "def write(sector):\n    copy(sector)\n    if sector <= 0:\n" ++
        "        raise ValueError('sector')\n";

    try expect_mentions(.python, source, &.{"sector"});
}

test "plain numeric payloads and bit comparisons have no extra input domain" {
    const source = "fn digits(value: u64) u64 {\n    return @rem(value, 10);\n}\n" ++
        "fn bits(value: u64) u64 {\n    return value & 255;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "indexing and variable divisors still require input checks" {
    const source = "fn at(values: *[16]u8, index: u32) u8 {\n" ++
        "    return values[index];\n}\n" ++
        "fn divide(value: u64, divisor: u64) u64 {\n" ++
        "    return @divTrunc(value, divisor);\n}\n";

    try expect_mentions(.zig, source, &.{ "index", "divisor" });
}

test "standard formatting validates a comptime format argument" {
    const source = "fn print(target: *[16]u8, comptime format: []const u8) void {\n" ++
        "    _ = std.mem.print(target, format, .{});\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "comptime parameters used for indexing still need bounds" {
    const source = "fn at(values: *[16]u8, comptime index: u32) u8 {\n" ++
        "    return values[index];\n}\n";

    try expect_mentions(.zig, source, &.{"index"});
}

test "a force unwrap of a type parameter uses it in part" {
    const source = "fn forced(comptime T: type, unwrapped: T) void {\n" ++
        "    sink(unwrapped.?);\n}\n\n" ++
        "fn spaced(comptime T: type, spacing: T) void {\n    sink(spacing. ?);\n}\n\n" ++
        "fn whole(comptime T: type, passed: T) void {\n    sink(passed);\n}\n\n" ++
        "fn sink(value: anytype) void {\n    _ = value;\n}\n";

    try expect_mentions(.zig, source, &.{ "assert unwrapped at", "assert spacing at" });
}

test "unchecked casts arithmetic shifts and zero divisors remain reported" {
    const source = "const zero = 0;\n" ++
        "fn cast(value: u64) u8 { return @intCast(value); }\n" ++
        "fn add(value: u64) u64 { return 1 + value; }\n" ++
        "fn shift(value: u64) u64 { return @as(u64, 1) << value; }\n" ++
        "fn divide(value: u64) u64 { return @divTrunc(value, zero); }\n";

    try expect_mentions(.zig, source, &.{ "value", "value", "value", "value" });
}

test "random capabilities do not need an artificial value constraint" {
    const source = "fn draw(random: std.Random) u64 {\n" ++
        "    return random.int(u64);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "opaque payloads can be copied into the final field of a record" {
    const source = "fn store(target: *Record, value: Value) void {\n" ++
        "    target.* = .{ .value = value };\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "inspecting an opaque payload still needs its contract" {
    const source = "fn store(target: *Record, value: Value) void {\n" ++
        "    target.* = .{ .value = value.field };\n}\n";

    try expect_mentions(.zig, source, &.{"value"});
}

test "a derived offset can be checked after full domain computation" {
    const source = "fn render(target: *[16]u8, value: u64) u8 {\n" ++
        "    const offset = if (value > 0) 1 else 0;\n    assert(offset < target.len);\n" ++
        "    return target[offset];\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a derived offset checked after indexing remains too late" {
    const source = "fn render(target: *[16]u8, value: u64) u8 {\n" ++
        "    const offset = value;\n    const byte = target[offset];\n" ++
        "    assert(offset < target.len);\n    return byte;\n}\n";

    try expect_mentions(.zig, source, &.{"value"});
}

test "a helper with a narrower precondition does not establish a full domain" {
    const source = "fn narrow(value: u64) u8 {\n    assert(value < 10);\n" ++
        "    return @intCast(value);\n}\n" ++
        "fn forward(value: u64) u8 {\n    return narrow(value);\n}\n";

    try expect_mentions(.zig, source, &.{"value"});
}

test "standard PRNG initialization accepts every seed" {
    const source = "fn seeded(seed: u64) std.Random.DefaultPrng {\n" ++
        "    return std.Random.DefaultPrng.init(seed);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "checked intermediate values stop propagating unchecked input" {
    const source = "fn bucket(value: u64) u64 {\n" ++
        "    const first = value & 15;\n    assert(first < 16);\n" ++
        "    const second = (first + 1) & 15;\n    return second;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a conditional check does not validate a derived offset on every path" {
    const source = "fn at(target: *[16]u8, value: u64, checked: bool) u8 {\n" ++
        "    const offset = value;\n    if (checked) assert(offset < target.len);\n" ++
        "    return target[offset];\n}\n";

    try expect_mentions(.zig, source, &.{"value"});
}

test "overflowing arithmetic in a bounds guard is not validation" {
    const source = "fn write(source: []const u8, count: u32) error{Full}!void {\n" ++
        "    if (count + source.len > 16) return error.Full;\n    copy(source);\n}\n";

    try expect_mentions(.zig, source, &.{"source"});
}

test "union payload reads are not plain scalar comparisons" {
    const source = "const Value = union(enum) { number: u64, flag: bool };\n" ++
        "fn compare(value: Value) bool { return value.flag; }\n";

    try expect_mentions(.zig, source, &.{"value"});
}

test "a value the function encodes whole with std.mem.writeInt has no input domain" {
    const source = "const Writer = struct {\n    buffer: [8]u8,\n\n" ++
        "    fn put_raw(writer: *Writer, comptime T: type, value: T) void {\n" ++
        "        std.mem.writeInt(T, writer.buffer[0..@sizeOf(T)], value, .little);\n" ++
        "    }\n\n" ++
        "    pub fn put_u32(writer: *Writer, value: u32) void {\n" ++
        "        writer.put_raw(u32, value);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a value that picks the target of std.mem.writeInt or reaches an unknown method is reported" {
    const source = "fn put(target: *[8]u8, offset: u32) void {\n" ++
        "    std.mem.writeInt(u32, target[offset..][0..4], 1, .little);\n}\n" ++
        "fn send(writer: *Writer, value: u32) void {\n    writer.transmit(value);\n}\n";

    try expect_mentions(.zig, source, &.{ "offset", "value" });
}

test "a method forwarding into a method with a narrower precondition is reported" {
    const source = "const Writer = struct {\n    count: u32,\n\n" ++
        "    fn narrow(writer: *Writer, value: u32) void {\n" ++
        "        assert(value < 10);\n        writer.count = value;\n    }\n\n" ++
        "    pub fn forward(writer: *Writer, value: u32) void {\n" ++
        "        writer.narrow(value);\n    }\n};\n";

    try expect_mentions(.zig, source, &.{"value"});
}

test "a forward is judged by the one parameter it reaches" {
    const source = "fn handle(message: u32, slot: u32) bool {\n" ++
        "    assert(slot < 4);\n\n    return message == slot;\n}\n\n" ++
        "fn forward(message: u32, slot: u32) bool {\n" ++
        "    return handle(message, slot);\n}\n";

    try expect_mentions(.zig, source, &.{"assert slot at entry"});
}

test "a forward past the parameter limit reports like a forward to a missing parameter" {
    const head = "fn sink(value: u32, limit: u32) bool {\n    assert(limit > 0);\n\n" ++
        "    return value == limit;\n}\n\npub fn source(value: u32) bool {\n    return sink(";

    const missing = head ++ "0, 0, value);\n}\n";

    const over = comptime text: {
        var text: []const u8 = head;

        for (0..300) |_| text = text ++ "0, ";

        break :text text ++ "value);\n}\n";
    };

    var expected = try testing.analyze(@This(), .zig, missing);
    defer expected.deinit();

    var found = try testing.analyze(@This(), .zig, over);
    defer found.deinit();

    try std.testing.expectEqual(@as(u32, 1), expected.count());
    try std.testing.expectEqual(expected.count(), found.count());
    try std.testing.expectEqual(expected.span(0).offset, found.span(0).offset);
    try std.testing.expectEqualStrings(expected.message(0), found.message(0));
}

fn expect_one_before(
    options: *const struct { marker: []const u8, part: []const u8, source: []const u8 },
) !void {
    const marker = options.marker;
    const part = options.part;
    const source = options.source;

    assert(source.len > 0);
    assert(marker.len > 0);
    assert(part.len > 0);

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    const end = std.mem.find(u8, source, marker).?;

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(findings.span(0).offset < end);
    try std.testing.expect(std.mem.find(u8, findings.message(0), part) != null);
}

test "a forward is followed four calls deep and no further" {
    const source = "pub fn first(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return second(value, limit);\n}\n\n" ++
        "fn second(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return third(value, limit);\n}\n\n" ++
        "fn third(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fourth(value, limit);\n}\n\n" ++
        "fn fourth(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fifth(value, limit);\n}\n\n" ++
        "fn fifth(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return sixth(value, limit);\n}\n\n" ++
        "fn sixth(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return value == limit;\n}\n";

    try expect_one_before(&.{
        .marker = "fn second",
        .part = "assert value at entry",
        .source = source,
    });
}

test "a callee that accepts every parameter it takes accepts a value past that depth" {
    const source = "pub fn first(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return second(value, limit);\n}\n\n" ++
        "fn second(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return third(value, limit);\n}\n\n" ++
        "fn third(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fourth(value, limit);\n}\n\n" ++
        "fn fourth(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fifth(value, limit);\n}\n\n" ++
        "fn fifth(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return sixth(value);\n}\n\n" ++
        "fn sixth(value: u32) bool {\n    return value == 7;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a cycle of forwards ends at the depth limit" {
    const source = "pub fn ping(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return pong(value, limit);\n}\n\n" ++
        "fn pong(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return ping(value, limit);\n}\n";

    try expect_mentions(.zig, source, &.{ "assert value at entry", "assert value at entry" });
}

test "a method of the receiver's type is followed as deep as a function" {
    const source = "const Counter = struct {\n    total: u32,\n\n" ++
        "    fn matches(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
        "        assert(limit > 0);\n\n        return counter.total == value;\n    }\n};\n\n" ++
        "pub fn first(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return second(counter, value, limit);\n}\n\n" ++
        "fn second(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return third(counter, value, limit);\n}\n\n" ++
        "fn third(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fourth(counter, value, limit);\n}\n\n" ++
        "fn fourth(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fifth(counter, value, limit);\n}\n\n" ++
        "fn fifth(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return counter.matches(value, limit);\n}\n";

    try expect_one_before(&.{
        .marker = "fn second",
        .part = "assert value at entry",
        .source = source,
    });
}

test "a method called on the parameter itself is followed as deep as a function" {
    const source = "const Names = struct {\n    values: []const []const u8,\n\n" ++
        "    fn is_empty(names: Names, limit: u32) bool {\n        assert(limit > 0);\n\n" ++
        "        return names.values.len == 0;\n    }\n};\n\n" ++
        "pub fn first(names: Names, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return second(names, limit);\n}\n\n" ++
        "fn second(names: Names, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return third(names, limit);\n}\n\n" ++
        "fn third(names: Names, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fourth(names, limit);\n}\n\n" ++
        "fn fourth(names: Names, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return fifth(names, limit);\n}\n\n" ++
        "fn fifth(names: Names, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n    return names.is_empty(limit);\n}\n";

    try expect_one_before(&.{
        .marker = "fn second",
        .part = "assert names at entry",
        .source = source,
    });
}

test "a parameter named only inside a return does not flow into the binding" {
    const source = "const Create = struct {\n    params: ?*anyopaque,\n};\n\n" ++
        "fn fallback(message: u32) isize {\n    return if (message == 0) 0 else 1;\n}\n\n" ++
        "fn store(context: *anyopaque) void {\n    _ = context;\n}\n\n" ++
        "fn procedure(message: u32, create: *const Create) isize {\n" ++
        "    if (message == 1) {\n" ++
        "        const context = create.params orelse return fallback(message);\n\n" ++
        "        store(@ptrCast(context));\n    }\n\n" ++
        "    return fallback(message);\n}\n\n" ++
        "fn widened(width: u32) u32 {\n" ++
        "    const value = if (width > 4) width else return width;\n\n" ++
        "    return value * 2;\n}\n";

    try expect_mentions(.zig, source, &.{"assert width at entry"});
}

test "a field named like a parameter is not a use of the parameter" {
    const source = "const Completion = struct {\n    context: ?*anyopaque,\n" ++
        "    callback: *const fn (*Completion) void,\n};\n\n" ++
        "fn next_tick(\n    comptime Context: type,\n    context: Context,\n" ++
        "    comptime callback: fn (Context, *Completion) void,\n" ++
        "    completion: *Completion,\n) void {\n" ++
        "    completion.* = .{\n        .context = context,\n        .callback = struct {\n" ++
        "            fn on_complete(done: *Completion) void {\n" ++
        "                callback(@ptrCast(@alignCast(done.context)), done);\n" ++
        "            }\n        }.on_complete,\n    };\n}\n\n" ++
        "fn scaled(comptime Value: type, value: Value) Value {\n    return value * 2;\n}\n";

    try expect_mentions(.zig, source, &.{"assert value at entry"});
}

test "a type declared in the body is not a copy of the parameter it mentions" {
    const source = "fn TableType(comptime Key: type, comptime sentinel: Key) type {\n" ++
        "    return struct {\n        pub const sentinel_key = sentinel;\n\n" ++
        "        pub const Builder = struct {\n            key_max: Key,\n\n" ++
        "            pub fn finish(builder: *Builder) void {\n" ++
        "                assert(builder.key_max < sentinel_key);\n            }\n        };\n" ++
        "    };\n}\n\n" ++
        "fn LimitType(comptime Key: type, comptime limit: Key) type {\n" ++
        "    return struct {\n        pub const doubled = limit * 2;\n    };\n}\n";

    try expect_mentions(.zig, source, &.{"assert limit at entry"});
}

test "an opaque handle forwarded through a total conversion needs no contract" {
    const source = "const Code = enum(u32) { _ };\n\n" ++
        "fn sink(value: u32) bool {\n    return value == 7;\n}\n\n" ++
        "fn post(code: Code) bool {\n    return sink(@" ++ "intFromEnum(code));\n}\n\n" ++
        "fn inspect(code: Code) bool {\n    return sink(@" ++ "intFromEnum(code) + 1);\n}\n";

    try expect_mentions(.zig, source, &.{"assert code at entry"});
}

test "copied sizes and returned state keep their construction contract when a reader refuses" {
    const source = "const Record = struct {\n    length: u16,\n    value: u64,\n\n" ++
        "    fn check(record: Record) bool {\n        assert(record.length > 0);\n" ++
        "        assert(record.value > 0);\n\n        return record.length == 1;\n    }\n" ++
        "};\n\n" ++
        "fn size(target: *Record, length: u16) void { target.length = length; }\n" ++
        "fn state(value: u64) Record { return .{ .value = value }; }\n" ++
        "fn ext_size(target: *External, length: u16) void { target.length = length; }\n" ++
        "fn ext_state(value: u64) External { return .{ .value = value }; }\n";

    try expect_mentions(.zig, source, &.{ "length", "value" });
}

fn analyze_fuzz(source: []const u8) !testing.Findings {
    assert(source.len > 0);

    const subject = @This();

    const InFuzz = struct {
        pub const rule = subject.rule;

        pub fn run(context: *const Context, sink: *Sink) void {
            var scoped = context.*;

            scoped.path = "src/model_fuzz.zig";

            subject.run(&scoped, sink);
        }
    };

    return testing.analyze(InFuzz, .zig, source);
}

test "full range integer test inputs can be sent to the subject under test" {
    const source = "fn check(value: u64) void { subject.accept(value); }\n";
    var fuzz = try analyze_fuzz(source);
    defer fuzz.deinit();

    try std.testing.expectEqual(@as(u32, 0), fuzz.count());
    try expect_mentions(.zig, source, &.{"value"});
}

test "fuzz inputs still need bounds before indexing or narrowing" {
    const source = "fn at(target: *[16]u8, index: u32) u8 { return target[index]; }\n" ++
        "fn cast(value: u64) u8 { return @intCast(value); }\n";

    var findings = try analyze_fuzz(source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
}

test "a mutable working copy can retain the full numeric domain" {
    const source = "fn digit(value: u64) u64 {\n    var remaining = value;\n" ++
        "    remaining = @divTrunc(remaining, 10);\n    return @rem(remaining, 10);\n}\n" ++
        "fn render(value: u64) u64 { return digit(value); }\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a local the body changes through its address carries a postcondition" {
    const source = "fn stepped(mix: *u64) void {\n    mix.* +%= 1;\n}\n\n" ++
        "pub fn seeded(seed: u64) u64 {\n    var mix = seed;\n\n    stepped(&mix);\n" ++
        "    assert(mix != seed);\n\n    return mix;\n}\n\n" ++
        "pub fn copied(seed: u64) u64 {\n    var mix = seed;\n\n    mix +%= 1;\n" ++
        "    assert(seed != 0);\n\n    return mix;\n}\n";

    try expect_mentions(.zig, source, &.{"assert seed at entry"});
}

test "a struct parameter read through total uses of its fields needs no contract" {
    const source = "const Point = struct {\n    line: u32,\n    character: u32,\n};\n\n" ++
        "const Range = struct {\n    start: Point,\n    end: Point,\n};\n\n" ++
        "fn line_clamped(point: Point, count: u32) u32 {\n    assert(count > 0);\n\n" ++
        "    return @min(point.line, count - 1);\n}\n\n" ++
        "fn ordered(range: Range) bool {\n    return range.start.line <= range.end.line;\n}\n\n" ++
        "fn shifted(point: Point) u32 {\n    return point.line + 1;\n}\n";

    try expect_mentions(.zig, source, &.{"assert point at entry"});
}

test "an integer read through total uses needs no contract" {
    const source = "fn order_of(index: u32, held: u32) std.math.Order {\n" ++
        "    assert(held > 0);\n\n    return std.math.order(index, held);\n}\n\n" ++
        "fn widest(value: u32, limit: u32) u32 {\n    assert(limit > 0);\n\n" ++
        "    return @max(value, limit);\n}\n\n" ++
        "fn bounded(value: u64, limit: u64) u32 {\n    assert(limit < 256);\n\n" ++
        "    return @intCast(@min(value, limit));\n}\n\n" ++
        "fn inclusive(max: u32) u32 {\n    if (max == std.math.maxInt(u32)) return 0;\n\n" ++
        "    const less_than = max + 1;\n\n    assert(less_than > 0);\n\n" ++
        "    return less_than;\n}\n\n" ++
        "fn filled(bitmap: *[32]u8, low: u8, high: u8) void {\n" ++
        "    if (low > high) return;\n\n" ++
        "    for (@as(usize, low)..@as(usize, high) + 1) |byte| {\n" ++
        "        bitmap[byte >> 3] |= @as(u8, 1) << @intCast(byte & 7);\n    }\n}\n\n" ++
        "fn spread(weight_total: u64, available: u32) u32 {\n" ++
        "    assert(available > 0);\n\n" ++
        "    const weighted: u32 = " ++
        "@intCast(@min(@divFloor(weight_total, 1 << 14), available));\n\n" ++
        "    return weighted;\n}\n\n" ++
        "fn unguarded(max: u32) u32 {\n    const less_than = max + 1;\n\n" ++
        "    return less_than;\n}\n\n" ++
        "fn open_range(bitmap: *[32]u8, low: u8, high: u8) void {\n" ++
        "    for (@as(usize, low)..@as(usize, high) + 1) |byte| {\n" ++
        "        bitmap[byte >> 3] = 1;\n    }\n}\n";

    try expect_mentions(.zig, source, &.{ "assert max at entry", "assert low, high at entry" });
}

test "a float read through total uses needs no contract" {
    const source = "pub fn halved(x: f64) f64 {\n    if (std.math.isNan(x)) return x;\n\n" ++
        "    return x * 0.5;\n}\n\n" ++
        "pub fn narrowed(x: f64) u32 {\n    return @intFromFloat(x);\n}\n";

    try expect_mentions(.zig, source, &.{"assert x at entry"});
}

test "a comptime assertion stays inside the entry window" {
    const source = "fn f(x: u32) u32 {\n    comptime assert(@sizeOf(u32) == 4);\n" ++
        "    assert(x > 0);\n\n    return x + 1;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "overflowing arithmetic on any integer type or field is not a total use" {
    const source = "const Count = u32;\nconst Wide = struct { n: u32 };\n\n" ++
        "var sink: u32 = 0;\n\n" ++
        "fn native(x: c_int) c_int {\n    return x + 1;\n}\n\n" ++
        "fn generic(x: anytype) u32 {\n    return x + 1;\n}\n\n" ++
        "fn counted(x: Count) Count {\n    return x + 1;\n}\n\n" ++
        "fn scaled(x: c_int) bool {\n    return x * 1000 > 5;\n}\n\n" ++
        "fn compared(x: c_int, y: c_int) bool {\n    assert(y > 0);\n\n" ++
        "    return y < x * 1000;\n}\n\n" ++
        "pub fn stored(w: Wide) void {\n    sink = w.n * 2;\n}\n\n" ++
        "pub fn copied(w: Wide) void {\n    const x = w.n * 2;\n\n    sink = x;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert w at entry",
        "assert w at entry",
    });
}

test "an argument tuple formatted by its own format string needs no contract" {
    const source = "pub fn put(comptime format: []const u8, arguments: anytype) void {\n" ++
        "    comptime assert(format.len > 0);\n\n    std.debug.print(format, arguments);\n}\n\n" ++
        "pub fn line(comptime format: []const u8, arguments: anytype) void {\n" ++
        "    comptime assert(format.len > 0);\n\n" ++
        "    std.debug.print(format ++ \"\\n\", arguments);\n}\n\n" ++
        "pub fn shown(arguments: anytype) void {\n" ++
        "    std.debug.print(\"{d}\\n\", arguments);\n}\n\n" ++
        "pub fn leaked(arguments: anytype) void {\n    work(arguments);\n}\n";

    try expect_mentions(.zig, source, &.{"assert arguments at entry"});
}

test "a handle the runtime issues carries no value to check" {
    const source = "pub fn main(init: std.process.Init) void {\n    _ = init.gpa;\n}\n\n" ++
        "pub fn sent(io: std.Io, file: std.Io.File, body: []const u8) !void {\n" ++
        "    assert(body.len > 0);\n\n    try file.writeStreamingAll(io, body);\n}\n\n" ++
        "fn arguments_of(arguments: std.process.Args) u32 {\n    return work(arguments);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an optional or slice whose every use handles null or empty needs no contract" {
    const source = "const Point = struct {\n    line: u32,\n    character: u32,\n};\n\n" ++
        "pub fn line_of(point: ?*const Point) ?u32 {\n" ++
        "    const held = point orelse return null;\n\n    return held.line;\n}\n\n" ++
        "pub fn chosen(filters: []const []const u8, own: []const []const u8) " ++
        "[]const []const u8 {\n    assert(own.len > 0);\n\n" ++
        "    return if (filters.len > 0) filters else own;\n}\n\n" ++
        "pub fn any_long(words: []const []const u8) bool {\n    for (words) |word| {\n" ++
        "        if (word.len > 8) return true;\n    }\n\n    return false;\n}\n\n" ++
        "pub fn first(bytes: []const u8) u8 {\n    return bytes[0];\n}\n\n" ++
        "pub fn forced(point: ?*const Point) u32 {\n    return point.?.line;\n}\n";

    try expect_mentions(.zig, source, &.{ "assert bytes at entry", "assert point at entry" });
}

test "a slice whose prefix the branch proves is long enough needs no contract" {
    const source = "pub fn tail(rest: []const u8) ?[]const u8 {\n" ++
        "    if (std.mem.startsWith(u8, rest, \"::\")) return rest[2..];\n\n" ++
        "    return null;\n}\n\n" ++
        "pub fn short(rest: []const u8) ?[]const u8 {\n" ++
        "    if (std.mem.startsWith(u8, rest, \":\")) return rest[2..];\n\n" ++
        "    return null;\n}\n";

    try expect_mentions(.zig, source, &.{"assert rest at entry"});
}

test "a request type named through a string or an import has no invalid value" {
    const source = "from django import http\n" ++
        "from rest_framework.request import Request\n\n\n" ++
        "def get(self, request: Request) -> Response:\n    return Response()\n\n\n" ++
        "def quoted(request: 'HttpRequest') -> None:\n    work(request)\n\n\n" ++
        "def full(request: django.http.request.HttpRequest) -> None:\n" ++
        "    work(request)\n\n\n" ++
        "def flagged(flag: \"bool\"):\n    return flag\n\n\n" ++
        "def module(request: http.HttpRequest) -> None:\n    work(request)\n\n\n" ++
        "def other(count: \"int\") -> int:\n    return count\n";

    try expect_mentions(.python, source, &.{"assert count at entry"});
}

test "a one line python function still has an empty window" {
    try expect_mentions(.python, "def f(v): return v * 2\n", &.{"assert v at entry"});
}

test "a python enum class declared in the file has no invalid value" {
    const source = "from enum import Enum, IntEnum, auto\n\n\n" ++
        "class Color(Enum):\n    RED = auto()\n    BLUE = auto()\n\n\n" ++
        "class Level(IntEnum):\n    LOW = 1\n    HIGH = 2\n\n\n" ++
        "class Plain:\n    RED = 1\n\n\n" ++
        "def painted(color: Color):\n    return color\n\n\n" ++
        "def leveled(level: Level):\n    return level\n\n\n" ++
        "def plain(value: Plain):\n    return value\n";

    try expect_mentions(.python, source, &.{"assert value at entry"});
}

test "a static method has no receiver" {
    const source = "class Shape:\n    @staticmethod\n    def s(self, x):\n        assert x\n\n" ++
        "    def bound(self, x):\n        assert x\n";

    try expect_mentions(.python, source, &.{"assert self at entry"});
}

test "a python generic and a bound lambda are reported" {
    const source = "def gen[T](a):\n    return a\n\n\nnone = lambda value: value\n";

    try expect_mentions(.python, source, &.{ "assert a at entry", "assert value at entry" });
}

test "an argument that opens with a dot is not a field read" {
    const source = "fn wrapped(kind: u8) void {\n    record(.{ .kind = kind });\n}\n\n" ++
        "fn tagged(kind: u8) void {\n    record(.kind, kind);\n}\n";

    try expect_mentions(.zig, source, &.{ "assert kind at entry", "assert kind at entry" });
}

test "a callee that refuses a value with a guard handles every value" {
    const source = "fn handle(slot: u32) bool {\n    if (slot >= 4) return false;\n\n" ++
        "    return slot == 2;\n}\n\n" ++
        "fn forward(slot: u32) bool {\n    return handle(slot);\n}\n\n" ++
        "fn asserted(slot: u32) bool {\n    assert(slot < 4);\n\n    return slot == 2;\n}\n\n" ++
        "fn forward_asserted(slot: u32) bool {\n    return asserted(slot);\n}\n\n" ++
        "fn gated(slot: u32) bool {\n    if (!check(slot)) return false;\n\n" ++
        "    return true;\n}\n\n" ++
        "fn forward_gated(slot: u32) bool {\n    return gated(slot);\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    if (findings.count() != 2) findings.print();

    const forward_asserted = std.mem.find(u8, source, "fn forward_asserted").?;
    const forward_gated = std.mem.find(u8, source, "fn forward_gated").?;

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(findings.span(0).offset > forward_asserted);
    try std.testing.expect(findings.span(0).offset < forward_gated);
    try std.testing.expect(findings.span(1).offset > forward_gated);
}

test "a comptime block that also computes is not an entry assertion" {
    const source = "fn sized(comptime count: u16) u16 {\n    comptime {\n" ++
        "        const doubled = count * 2;\n\n        assert(doubled > 0);\n    }\n\n" ++
        "    return count;\n}\n";

    try expect_mentions(.zig, source, &.{"assert count at entry"});
}

test "a binding declared again in a sibling scope is not a use of the parameter" {
    const source = "fn counted(items: []const []const u8) usize {\n    return items.len;\n}\n\n" ++
        "fn wired(filters: []const []const u8, own: []const []const u8) void {\n" ++
        "    assert(own.len > 0);\n\n    for (0..2) |_| {\n" ++
        "        const chosen = if (filters.len > 0) filters else own;\n\n" ++
        "        _ = counted(chosen);\n    }\n\n    for (0..2) |_| {\n" ++
        "        const chosen = if (filters.len > 0) filters else own;\n\n" ++
        "        _ = counted(chosen);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a slice indexed by the counter of its own loop needs no contract" {
    const source = "fn distinct(lines: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (lines, 0..) |line, index| {\n        if (index > 0) {\n" ++
        "            if (std.mem.eql(u8, lines[index - 1], line)) continue;\n        }\n\n" ++
        "        count += 1;\n    }\n\n    return count;\n}\n\n" ++
        "fn ahead(lines: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (lines, 0..) |line, index| {\n" ++
        "        if (std.mem.eql(u8, lines[index + 1], line)) count += 1;\n    }\n\n" ++
        "    return count;\n}\n";

    try expect_mentions(.zig, source, &.{"assert lines at entry"});
}

test "an element appended whole to a standard list needs no contract" {
    const source = "const std = @import(\"std\");\n" ++
        "const Texts = std.ArrayList([]const u8);\n\n" ++
        "fn kept(gpa: std.mem.Allocator, lines: []const []const u8) !Texts {\n" ++
        "    var unique: Texts = .empty;\n\n" ++
        "    for (lines) |line| {\n        try unique.append(gpa, line);\n    }\n\n" ++
        "    return unique;\n}\n\n" ++
        "fn counted(gpa: std.mem.Allocator, values: []const u32) !std.ArrayList(u32) {\n" ++
        "    var unique: std.ArrayList(u32) = .empty;\n\n" ++
        "    for (values) |value| {\n        try unique.append(gpa, value);\n    }\n\n" ++
        "    return unique;\n}\n\n" ++
        "fn queued(gpa: std.mem.Allocator, words: []const []const u8, queue: *Queue) !void {\n" ++
        "    for (words) |word| {\n        try queue.append(gpa, word);\n    }\n}\n";

    try expect_mentions(.zig, source, &.{ "assert values at entry", "assert words at entry" });
}

test "a slice returned whole in a record is stored like any other store" {
    const source = "const Lines = struct {\n    rest: []const u8,\n};\n\n" ++
        "const Record = struct {\n    length: u32,\n\n" ++
        "    fn check(record: Record) bool {\n        assert(record.length > 0);\n\n" ++
        "        return record.length == 1;\n    }\n};\n\n" ++
        "fn lines_of(text: []const u8) Lines {\n    return .{ .rest = text };\n}\n\n" ++
        "fn sized(length: u32) Record {\n    return .{ .length = length };\n}\n";

    try expect_mentions(.zig, source, &.{"assert length at entry"});
}

test "a slice indexed below its loop counter needs the counter proven large enough" {
    const source = "fn skipped(lines: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (lines, 0..) |line, index| {\n        if (index == 0) continue;\n" ++
        "        if (std.mem.eql(u8, lines[index - 1], line)) count += 1;\n    }\n\n" ++
        "    return count;\n}\n\n" ++
        "fn paired(lines: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (lines, 0..) |line, index| {\n        if (index >= 2) {\n" ++
        "            if (std.mem.eql(u8, lines[index - 2], line)) count += 1;\n        }\n" ++
        "    }\n\n    return count;\n}\n\n" ++
        "fn unguarded(lines: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (lines, 0..) |line, index| {\n" ++
        "        if (std.mem.eql(u8, lines[index - 1], line)) count += 1;\n    }\n\n" ++
        "    return count;\n}\n\n" ++
        "fn short(items: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (items, 0..) |item, index| {\n        if (index > 0) {\n" ++
        "            if (std.mem.eql(u8, items[index - 2], item)) count += 1;\n        }\n" ++
        "    }\n\n    return count;\n}\n";

    try expect_mentions(.zig, source, &.{ "assert lines at entry", "assert items at entry" });
}

test "a standard call through a file alias and an overflow builtin accept every value" {
    const source = "const std = @import(\"std\");\nconst math = std.math;\n" ++
        "const mem = @import(\"std\").mem;\n\n" ++
        "const checked = struct {\n    pub fn mulWide(comptime T: type, a: T, b: T) T {\n" ++
        "        return a * b;\n    }\n};\n\n" ++
        "fn product(b: u64, c: u64) u128 {\n    return math.mulWide(u64, b, c);\n}\n\n" ++
        "fn same(left: []const u8, right: []const u8) bool {\n" ++
        "    return mem.eql(u8, left, right);\n}\n\n" ++
        "fn carried(a: u64, carry: *u64) u64 {\n" ++
        "    const sum = @addWithOverflow(a, carry.*);\n\n" ++
        "    carry.* = sum[1];\n\n    return sum[0];\n}\n\n" ++
        "fn narrow(b: u64, c: u64) u64 {\n    return checked.mulWide(u64, b, c);\n}\n";

    try expect_mentions(.zig, source, &.{ "assert a, b at entry", "assert b, c at entry" });
}

test "an inline struct whose fields are compared and formatted needs no contract" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn note(comptime format: []const u8, arguments: anytype) void {\n" ++
        "    std.debug.print(format, arguments);\n}\n\n" ++
        "fn trailer(options: struct { refused: u32, safe: u32 }) void {\n" ++
        "    if (options.refused > 0) {\n" ++
        "        note(\"{d} refused\\n\", .{options.refused});\n\n" ++
        "        return;\n    }\n\n" ++
        "    if (options.safe > 0) std.debug.print(\"{d} safe\\n\", .{options.safe});\n}\n\n" ++
        "fn widened(count: u32) void {\n    std.debug.print(\"{d}\\n\", .{count + 1});\n}\n\n" ++
        "fn passed(index: u32) void {\n    take(\"{d}\", .{index});\n}\n";

    try expect_mentions(.zig, source, &.{ "assert count at entry", "assert index at entry" });
}

test "an optional forced with orelse unreachable still needs its contract" {
    const source = "const Point = struct {\n    line: u32,\n};\n\n" ++
        "pub fn defaulted(count: ?u32) u32 {\n    return count orelse 0;\n}\n\n" ++
        "pub fn forced(count: ?u32) u32 {\n    return count orelse unreachable;\n}\n\n" ++
        "pub fn bound(point: ?*const Point) u32 {\n" ++
        "    const held = point orelse unreachable;\n\n    return held.line;\n}\n";

    try expect_mentions(.zig, source, &.{ "assert count at entry", "assert point at entry" });
}

test "a comptime integer accepts arithmetic because the compiler evaluates it exactly" {
    const source = "fn sum(comptime a: comptime_int, comptime b: comptime_int) comptime_int {\n" ++
        "    return a + b;\n}\n\n" ++
        "fn scaled(x: comptime_int) u32 {\n    return x * 1000;\n}\n\n" ++
        "fn widened(x: u32) u32 {\n    return x * 1000;\n}\n";

    try expect_mentions(.zig, source, &.{"assert x at entry"});
}

test "a struct parameter that receives a method of its own type is judged by that method" {
    const source = "const Names = struct {\n    values: []const []const u8,\n\n" ++
        "    fn is_empty(names: Names) bool {\n        return names.values.len == 0;\n    }\n\n" ++
        "    fn first(names: Names) []const u8 {\n        assert(names.values.len > 0);\n\n" ++
        "        return names.values[0];\n    }\n};\n\n" ++
        "pub fn emptied(names: Names) bool {\n    return names.is_empty();\n}\n\n" ++
        "pub fn leading(names: Names) []const u8 {\n    return names.first();\n}\n";

    try expect_mentions(.zig, source, &.{"assert names at entry"});
}

test "an unwrapped optional or an element that receives a method is judged by that method" {
    const source = "const Names = struct {\n    values: []const []const u8,\n\n" ++
        "    fn is_empty(names: Names) bool {\n        return names.values.len == 0;\n    }\n\n" ++
        "    fn first(names: Names) []const u8 {\n        assert(names.values.len > 0);\n\n" ++
        "        return names.values[0];\n    }\n};\n\n" ++
        "pub fn emptied(names: ?Names) bool {\n    const held = names orelse return true;\n\n" ++
        "    return held.is_empty();\n}\n\n" ++
        "pub fn each(lists: []const Names) bool {\n    for (lists) |list| {\n" ++
        "        if (list.is_empty()) return true;\n    }\n\n    return false;\n}\n\n" ++
        "pub fn leading(names: ?Names) []const u8 {\n" ++
        "    const held = names orelse return \"\";\n\n    return held.first();\n}\n";

    try expect_mentions(.zig, source, &.{"assert names at entry"});
}

test "a function called through a namespace struct keeps its argument position" {
    const source = "const Inner = struct {\n" ++
        "    fn helper(value: u32, scale: u32) u32 {\n" ++
        "        assert(value > 0);\n\n        return scale;\n    }\n};\n\n" ++
        "pub fn through_inner(value: u32, scale: u32) u32 {\n" ++
        "    return Inner.helper(value, scale);\n}\n\n" ++
        "pub fn through_alias(value: u32, scale: u32) u32 {\n" ++
        "    const alias = Inner;\n\n    return alias.helper(value, scale);\n}\n";

    try expect_mentions(.zig, source, &.{ "assert value at entry", "assert value at entry" });
}

test "a field stored whole is judged by the type its struct declares for it" {
    const source = "const Kind = enum { float, value };\n\n" ++
        "const Judging = struct {\n    arithmetic_total: bool,\n" ++
        "    fields_readable: bool,\n};\n\n" ++
        "const Judged = struct {\n    kind: Kind,\n    readable: bool,\n" ++
        "    typed: []const u8,\n    count: u32,\n};\n\n" ++
        "var kinds: [4]Kind = undefined;\nvar names: [4][]const u8 = undefined;\n" ++
        "var counts: [4]u32 = undefined;\n\n" ++
        "pub fn returned(judged: Judged) Judging {\n    return .{\n" ++
        "        .arithmetic_total = judged.kind == .float,\n" ++
        "        .fields_readable = judged.readable,\n    };\n}\n\n" ++
        "pub fn stored_kind(judged: Judged) void {\n    kinds[0] = judged.kind;\n}\n\n" ++
        "pub fn stored_typed(judged: Judged) void {\n    names[0] = judged.typed;\n}\n\n" ++
        "pub fn stored_count(judged: Judged) void {\n    counts[0] = judged.count;\n}\n";

    try expect_mentions(.zig, source, &.{"assert judged at entry"});
}

test "a forward at or past argument position 256 is refused without panicking" {
    const zero_1 = "0, ";
    const zero_3 = zero_1 ++ zero_1 ++ zero_1;
    const zero_4 = zero_3 ++ zero_1;
    const zero_16 = zero_4 ++ zero_4 ++ zero_4 ++ zero_4;
    const zero_64 = zero_16 ++ zero_16 ++ zero_16 ++ zero_16;
    const zero_192 = zero_64 ++ zero_64 ++ zero_64;
    const zero_48 = zero_16 ++ zero_16 ++ zero_16;
    const zero_12 = zero_4 ++ zero_4 ++ zero_4;
    const zero_255 = zero_192 ++ zero_48 ++ zero_12 ++ zero_3;
    const zero_260 = zero_192 ++ zero_64 ++ zero_4;
    const zero_300 = zero_260 ++ zero_16 ++ zero_16 ++ zero_4 ++ zero_4;

    const local_source =
        "fn sink(value: u32, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n" ++
        "    return value == limit;\n" ++
        "}\n\n" ++
        "pub fn source(value: u32) bool {\n" ++
        "    return sink(" ++ zero_300 ++ "value);\n" ++
        "}\n";

    try expect_mentions(.zig, local_source, &.{"assert value at entry"});

    const box_header =
        "const Box = struct {\n" ++
        "    fn sink(box: *const Box, value: u32, limit: u32) bool {\n" ++
        "        assert(limit > 0);\n\n" ++
        "        return box != undefined and value == limit;\n" ++
        "    }\n" ++
        "};\n\n";

    const method_boundary = box_header ++
        "pub fn source(box: *const Box, value: u32) bool {\n" ++
        "    return box.sink(" ++ zero_255 ++ "value);\n" ++
        "}\n";

    try expect_mentions(.zig, method_boundary, &.{"assert value at entry"});

    const method_past = box_header ++
        "pub fn source(box: *const Box, value: u32) bool {\n" ++
        "    return box.sink(" ++ zero_260 ++ "value);\n" ++
        "}\n";

    try expect_mentions(.zig, method_past, &.{"assert value at entry"});

    const remote_source =
        "pub fn source(value: u32) bool {\n" ++
        "    return external(" ++ zero_260 ++ "value);\n" ++
        "}\n";

    try expect_mentions(.zig, remote_source, &.{"assert value at entry"});

    const slice_source =
        "fn sink(bytes: []const u8, limit: u32) bool {\n" ++
        "    assert(limit > 0);\n\n" ++
        "    return bytes.len == limit;\n" ++
        "}\n\n" ++
        "pub fn source(bytes: []const u8) bool {\n" ++
        "    return sink(" ++ zero_260 ++ "bytes);\n" ++
        "}\n";

    try expect_mentions(.zig, slice_source, &.{"assert bytes at entry"});
}

test "a for loop over a slice field of a struct parameter is judged by its captures" {
    const source = "const Plain = struct {\n    items: []const u8,\n};\n\n" ++
        "fn loop_only(plain: Plain) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (plain.items) |_| count +%= 1;\n\n    return count;\n}\n\n" ++
        "fn indexed(plain: Plain) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (plain.items, 0..) |item, index| {\n" ++
        "        if (item == index) count +%= 1;\n    }\n\n    return count;\n}\n\n" ++
        "fn summed(plain: Plain) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (plain.items) |item| count += item;\n\n    return count;\n}\n";

    try expect_mentions(.zig, source, &.{"assert plain at entry"});
}

test "a field read through @field is judged as the field it names" {
    const source = "const Thresholds = struct {\n    first_max: u32,\n    second_max: u32,\n\n" ++
        "    fn validate(thresholds: Thresholds) bool {\n" ++
        "        inline for (@typeInfo(Thresholds).@\"struct\".field_names) |name| {\n" ++
        "            if (@field(thresholds, name) == 0) return false;\n        }\n\n" ++
        "        return true;\n    }\n\n" ++
        "    fn widened(thresholds: Thresholds) u32 {\n        var total: u32 = 0;\n\n" ++
        "        inline for (@typeInfo(Thresholds).@\"struct\".field_names) |name| {\n" ++
        "            total += @field(thresholds, name);\n        }\n\n" ++
        "        return total;\n    }\n};\n";

    try expect_mentions(.zig, source, &.{"assert thresholds at entry"});
}

test "a parameter returned as the default of orelse is returned whole" {
    const source = "const Code = enum(u32) { _ };\n\n" ++
        "fn pick(table: []const ?[]const u8, index: u32, fallback: []const u8) []const u8 {\n" ++
        "    assert(index < table.len);\n\n    return table[index] orelse fallback;\n}\n\n" ++
        "fn code_or(codes: []const ?Code, index: u32, fallback: Code) Code {\n" ++
        "    assert(index < codes.len);\n\n    return codes[index] orelse fallback;\n}\n\n" ++
        "fn bound(table: []const ?[]const u8, index: u32, fallback: []const u8) usize {\n" ++
        "    assert(index < table.len);\n\n    const held = table[index] orelse fallback;\n\n" ++
        "    return held.len;\n}\n\n" ++
        "fn first(table: []const ?[]const u8, index: u32, fallback: []const u8) u8 {\n" ++
        "    assert(index < table.len);\n\n    const held = table[index] orelse fallback;\n\n" ++
        "    return held[0];\n}\n";

    try expect_mentions(.zig, source, &.{"assert fallback at entry"});
}

test "the standard sort searches accept every slice and context" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn start_at_or_before(offset: u32, start: u32) bool {\n" ++
        "    return start <= offset;\n}\n\n" ++
        "fn order_of(hash: u32, item: u32) std.math.Order {\n" ++
        "    return std.math.order(hash, item);\n}\n\n" ++
        "fn partitioned(starts: []const u32, offset: u32) usize {\n" ++
        "    return std.sort.partitionPoint(u32, starts, offset, start_at_or_before);\n}\n\n" ++
        "fn bounded(names: []const u32, hash: u32) usize {\n" ++
        "    return std.sort.lowerBound(u32, names, hash, order_of);\n}\n\n" ++
        "fn upper(names: []const u32, hash: u32) usize {\n" ++
        "    return std.sort.upperBound(u32, names, hash, order_of);\n}\n\n" ++
        "fn found(names: []const u32, hash: u32) ?usize {\n" ++
        "    return std.sort.binarySearch(u32, names, hash, order_of);\n}\n\n" ++
        "fn ranged(names: []const u32, hash: u32) struct { usize, usize } {\n" ++
        "    return std.sort.equalRange(u32, names, hash, order_of);\n}\n\n" ++
        "fn smallest(names: []const u32, hash: u32) ?usize {\n" ++
        "    return std.sort.argMin(u32, names, hash, less);\n}\n";

    try expect_mentions(.zig, source, &.{"assert names, hash at entry"});
}

test "a byte placed in a record the function returns accepts each value" {
    const source = "const Narrow = struct {\n    character: u8,\n    line: u8,\n};\n\n" ++
        "const Point = struct {\n    character: u32,\n    line: u32,\n};\n\n" ++
        "const Record = struct {\n    character: u32,\n\n" ++
        "    fn check(record: Record) bool {\n        assert(record.character > 0);\n\n" ++
        "        return record.character == 1;\n    }\n};\n\n" ++
        "fn store_narrow(character: u8, line: u8) Narrow {\n" ++
        "    return .{ .character = character, .line = line };\n}\n\n" ++
        "fn position_of(options: struct { character: u8, line: u8 }) Point {\n" ++
        "    return .{ .character = options.character, .line = options.line };\n}\n\n" ++
        "fn widened(character: u32) Record {\n    return .{ .character = character };\n}\n";

    try expect_mentions(.zig, source, &.{"assert character at entry"});
}

test "a field read through @field right after a payload capture is no bitwise operand" {
    const source = "const Range = struct {\n    min: u32,\n\n" ++
        "    pub fn at_least(range: Range, version: u32) bool {\n" ++
        "        assert(version > 0);\n\n        return range.min >= version;\n    }\n};\n\n" ++
        "const Versions = union {\n    semver: Range,\n    linux: Range,\n};\n\n" ++
        "const Tag = enum { semver, linux };\n\n" ++
        "const Os = struct {\n    tag: Tag,\n    versions: Versions,\n};\n\n" ++
        "pub fn reached(os: Os, comptime tag: Tag, version: u32) bool {\n" ++
        "    assert(version > 0);\n\n" ++
        "    return switch (tag) {\n" ++
        "        inline .semver, .linux => |field| @field(os.versions, @tagName(field))" ++
        ".at_least(version),\n    };\n}\n";

    try expect_mentions(.zig, source, &.{"assert os at entry"});
}

test "every name a destructuring declaration binds aliases its own element" {
    const source = "const Triple = struct { u32, u32, u32 };\n\n" ++
        "const Named = struct { []const u8, u32 };\n\n" ++
        "const Coded = struct { u8, u32 };\n\n" ++
        "const Holder = struct {\n    code: u8,\n    count: u32,\n    name: []const u8,\n};\n\n" ++
        "pub fn middle(triple: Triple) u32 {\n" ++
        "    const first, const second, const third = triple;\n" ++
        "    if (first == third) return 0;\n\n    return second + 1;\n}\n\n" ++
        "pub fn compared(compared_triple: Triple) bool {\n" ++
        "    const first, const second, const third = compared_triple;\n\n" ++
        "    return first == second and second == third;\n}\n\n" ++
        "pub fn stored(pair: Named, holder: *Holder) void {\n" ++
        "    const name, const count = pair;\n\n" ++
        "    holder.name = name;\n    holder.count = count;\n}\n\n" ++
        "pub fn coded(coded_pair: Coded, holder: *Holder) bool {\n" ++
        "    const code, const size = coded_pair;\n\n" ++
        "    holder.code = code;\n\n    return size > 4;\n}\n\n" ++
        "pub fn scaled(ratio_pair: struct { f64, u32 }) f64 {\n" ++
        "    const ratio, const count = ratio_pair;\n" ++
        "    if (count == 0) return 0;\n\n    return ratio * 2;\n}\n\n" ++
        "pub fn skipped(skipped_triple: Triple) u32 {\n" ++
        "    _, const second, _ = skipped_triple;\n\n    return second + 1;\n}\n\n" ++
        "pub fn typed(typed_triple: Triple) u32 {\n" ++
        "    const first: u32, const second: u32, const third: u32 = typed_triple;\n" ++
        "    if (first == third) return 0;\n\n    return second + 1;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert triple at entry",
        "assert pair at entry",
        "assert skipped_triple at entry",
        "assert typed_triple at entry",
    });
}

test "a value handed to a comptime function parameter is the caller's to check" {
    const source = "pub fn call_only(\n    comptime T: type,\n    items: []T,\n" ++
        "    comptime Context: type,\n    context: Context,\n" ++
        "    comptime less: fn (Context, T, T) bool,\n) void {\n" ++
        "    assert(items.len >= 2);\n\n    _ = less(context, items[0], items[1]);\n}\n\n" ++
        "pub fn held(\n    comptime Context: type,\n    context: Context,\n" ++
        "    less: *const fn (Context) bool,\n) bool {\n    return less(context);\n}\n";

    try expect_mentions(.zig, source, &.{"assert context at entry"});
}

test "a record field no reader in the file limits drops its construction contract" {
    const source = "const Set = struct {\n    bits: u128,\n\n" ++
        "    pub fn of_bits(bits: u128) Set {\n        return .{ .bits = bits };\n    }\n\n" ++
        "    pub fn count(set: Set) u32 {\n        return @popCount(set.bits);\n    }\n\n" ++
        "    pub fn contains(set: Set, mask: u128) bool {\n" ++
        "        return set.bits & mask != 0;\n    }\n\n" ++
        "    pub fn insert(set: *Set, mask: u128) void {\n        set.bits |= mask;\n    }\n\n" ++
        "    pub fn is_empty(set: Set) bool {\n        return set.bits == 0;\n    }\n};\n\n" ++
        "const Limited = struct {\n    value: u64,\n\n" ++
        "    pub fn of_value(value: u64) Limited {\n" ++
        "        return .{ .value = value };\n    }\n\n" ++
        "    pub fn next(limited: Limited) u64 {\n        return limited.value + 1;\n    }\n};\n";

    try expect_mentions(.zig, source, &.{ "assert value at entry", "assert limited at entry" });
}

test "a record field the file never reads drops its construction contract" {
    const source = "const Entry = struct {\n    binding: u32,\n\n" ++
        "    pub fn of_binding(binding: u32) Entry {\n" ++
        "        return .{ .binding = binding };\n    }\n};\n\n" ++
        "const Limited = struct {\n    value: u64,\n\n" ++
        "    pub fn of_value(value: u64) Limited {\n" ++
        "        return .{ .value = value };\n    }\n\n" ++
        "    pub fn next(limited: Limited) u64 {\n        return limited.value + 1;\n    }\n};\n";

    try expect_mentions(.zig, source, &.{ "assert value at entry", "assert limited at entry" });
}

test "a record field the file only writes drops its construction contract" {
    const source = "const Entry = struct {\n    binding: u32,\n\n" ++
        "    pub fn of_binding(binding: u32) Entry {\n" ++
        "        return .{ .binding = binding };\n    }\n\n" ++
        "    pub fn cleared(entry: *Entry) void {\n" ++
        "        entry.binding = 0;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a struct passed to a refusing call inside a returned record is not copied only" {
    const source = "const Location = struct {\n    offset: u32,\n    name: []const u8,\n};\n\n" ++
        "const Message = struct {\n    offset: u32,\n};\n\n" ++
        "const Result = union(enum) {\n    fail: Message,\n    index: u32,\n};\n\n" ++
        "const Pending = struct {\n    location: Location,\n};\n\n" ++
        "fn create(location: Location) Message {\n    assert(location.offset != 0);\n\n" ++
        "    return .{ .offset = location.offset };\n}\n\n" ++
        "pub fn lowered(pending: *Pending, failed: bool, location: Location) Result {\n" ++
        "    if (failed) return .{ .fail = create(location) };\n\n" ++
        "    pending.* = .{ .location = location };\n\n" ++
        "    return .{ .index = 0 };\n}\n";

    try expect_mentions(.zig, source, &.{"assert location at entry"});
}

test "a zig @TypeOf alias in the entry window asserts the parameter" {
    const source = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "pub fn init(pointer: anytype) *anyopaque {\n" ++
        "    const Ptr = @TypeOf(pointer);\n" ++
        "    assert(@typeInfo(Ptr) == .pointer);\n\n" ++
        "    return pointer;\n}\n\n" ++
        "pub fn unasserted(pointer: anytype) *anyopaque {\n" ++
        "    const Ptr = @TypeOf(pointer);\n    _ = Ptr;\n\n" ++
        "    return pointer;\n}\n";

    try expect_mentions(.zig, source, &.{"assert pointer at entry"});
}

test "a comptime block inside a returned type validates a comptime parameter" {
    const source = "pub const Options = struct { width: u32 };\n\n" ++
        "pub fn Packed(comptime T: type, comptime options: Options) type {\n" ++
        "    return struct {\n        pub const Zig = T;\n\n" ++
        "        comptime {\n            if (options.width == 0) @compileError(\"zero\");\n" ++
        "        }\n    };\n}\n\n" ++
        "pub fn UsedFirst(comptime T: type, comptime options: Options) type {\n" ++
        "    return struct {\n        pub const width = options.width + 1;\n\n" ++
        "        comptime {\n            if (options.width == 0) @compileError(\"zero\");\n" ++
        "        }\n    };\n}\n";

    try expect_mentions(.zig, source, &.{"assert options at entry"});
}

test "a member access string or comment does not mention a parameter" {
    const zig = "const Queue = struct { count: u32 };\n\n" ++
        "fn check_field(queue: *const Queue, count: u32) u32 {\n" ++
        "    assert(queue.count > 0);\n\n    return count + 1;\n}\n\n" ++
        "fn check_string(count: u32) u32 {\n    assert(\"count\".len > 0);\n\n" ++
        "    return count + 1;\n}\n\n" ++
        "fn check_comment(count: u32) u32 {\n    assert(ready // count\n    );\n\n" ++
        "    return count + 1;\n}\n\n" ++
        "fn check_decl(queue: *const Queue, count: u32) u32 {\n" ++
        "    const total = queue.count;\n    assert(count > 0);\n\n" ++
        "    return total + count;\n}\n";

    const python = "def open_url(page, url):\n" ++
        "    assert page.url.endswith(\"/phone.html\")\n    return url\n";

    try expect_mentions(.zig, zig, &.{
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
    });

    try expect_mentions(.python, python, &.{"assert url at entry"});
}

test "a zig print call with a tuple argument accepts every formatted value" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn show_debug(line: u32, name: []const u8) void {\n" ++
        "    std.debug.print(\"{s}:{d}\\n\", .{ name, line });\n}\n\n" ++
        "fn show_buf(out: []u8, value: u32) ![]u8 {\n" ++
        "    assert(out.len > 0);\n\n" ++
        "    return std.fmt." ++ "bufPrint(out, \"{d}\", .{value});\n}\n\n" ++
        "fn show_alloc(gpa: std.mem.Allocator, value: u32) ![]u8 {\n" ++
        "    return std.fmt." ++ "allocPrint(gpa, \"{d}\", .{value});\n}\n\n" ++
        "fn show_writer(writer: *std.Io.Writer, value: u32) !void {\n" ++
        "    try writer.print(\"{d}\\n\", .{value});\n}\n\n" ++
        "fn show_overflow(count: u32) void {\n" ++
        "    std.debug.print(\"{d}\\n\", .{count + 1});\n}\n";

    try expect_mentions(.zig, source, &.{"assert count at entry"});
}

test "a parameter tested only in a branch or switch header does not alias into the binding" {
    const source = "var table: [4]u8 = .{ 1, 2, 3, 4 };\n\n" ++
        "fn label_len(cpus: u32) usize {\n" ++
        "    const label = if (cpus == 1) \"cpu\" else \"cpus\";\n\n" ++
        "    return label.len + 1;\n}\n\n" ++
        "fn table_pick(wide: u32) u8 {\n" ++
        "    const index: usize = if (wide == 0) 1 else 2;\n\n" ++
        "    return table[index];\n}\n\n" ++
        "fn table_leak(wide: u32) u8 {\n" ++
        "    const index: usize = if (wide == 0) wide else 2;\n\n" ++
        "    return table[index];\n}\n";

    try expect_mentions(.zig, source, &.{"assert wide at entry"});
}

test "total zig stdlib functions and writer writeAll accept every value" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn parse_value(text: []const u8) !u32 {\n" ++
        "    const clean = std.mem.trim(u8, text, \" \");\n\n" ++
        "    return std.fmt.parseInt(u32, clean, 10);\n}\n\n" ++
        "fn check_text(text: []const u8, byte: u8) bool {\n" ++
        "    const head = std.mem.cutPrefix(u8, text, \"a\") orelse text;\n" ++
        "    const same = std.ascii.eqlIgnoreCase(head, \"b\");\n\n" ++
        "    return same and std.ascii.isDigit(byte);\n}\n\n" ++
        "fn checked_add(a: u32, b: u32) !u32 {\n" ++
        "    return std.math.add(u32, a, b);\n}\n\n" ++
        "fn write_bytes(writer: *std.Io.Writer, bytes: []const u8) !void {\n" ++
        "    try writer.writeAll(bytes);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "total zig builtins floatFromInt tagName and byte memset accept every value" {
    const tag_type = "const Tag = union(enum) { a: u32, b: bool };\n\n";
    const source = tag_type ++
        "fn to_float(value: u8) f64 {\n    return @floatFromInt(value);\n}\n\n" ++
        "fn tag_of(tag: Tag) []const u8 {\n    return @tagName(tag);\n}\n\n" ++
        "fn fill_byte(buf: []u8, fill: u8) void {\n    @memset(buf, fill);\n}\n\n" ++
        "fn fill_wide(buf: []u32, fill: u32) void {\n    @memset(buf, fill);\n}\n";

    try expect_mentions(.zig, source, &.{"assert fill at entry"});
}

test "a zig shift whose right operand fits the left operand width accepts every value" {
    const source = "fn mask32(position: u5) u32 {\n" ++
        "    return @as(u32, 1) << position;\n}\n\n" ++
        "fn mask8(position: u3) u8 {\n" ++
        "    return @as(u8, 1) << position;\n}\n\n" ++
        "fn mask16(position: u4) u16 {\n" ++
        "    return @as(u16, 1) << position;\n}\n\n" ++
        "fn mask64(position: u6) u64 {\n" ++
        "    return @as(u64, 1) << position;\n}\n\n" ++
        "fn mask128(position: u7) u128 {\n" ++
        "    return @as(u128, 1) << position;\n}\n\n" ++
        "fn bad24(position: u5) u24 {\n" ++
        "    return @as(u24, 1) << position;\n}\n\n" ++
        "fn bad64(position: u64) u64 {\n" ++
        "    return @as(u64, 1) << position;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert position at entry",
        "assert position at entry",
    });
}

test "widened zig arithmetic with constants and two widened parameters cannot overflow" {
    const source = "fn wide_u128(ns: u64) u128 {\n" ++
        "    return @as(u128, ns) * 2;\n}\n\n" ++
        "fn left_mul(x: u32) u64 {\n" ++
        "    return 1000 * @as(u64, x);\n}\n\n" ++
        "fn left_add(x: u32) u64 {\n" ++
        "    return 1 + @as(u64, x);\n}\n\n" ++
        "fn wide_pair(a: u32, b: u32) u64 {\n" ++
        "    return @as(u64, a) * b;\n}\n\n" ++
        "fn narrow_mul(x: u32) u32 {\n" ++
        "    return 1000 * x;\n}\n\n" ++
        "fn narrow_pair(a: u32, b: u32) u32 {\n" ++
        "    return @as(u32, a) * b;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert x at entry",
        "assert a, b at entry",
    });
}

test "parenthesized arithmetic divisors and conditional field stores remain reported" {
    const source = "const Held = struct { n: u32 };\n\n" ++
        "fn paren_add(x: u32) u32 {\n    return (x) + 1;\n}\n\n" ++
        "fn paren_div(x: u32) u32 {\n    return 100 / (x);\n}\n\n" ++
        "fn cond_store(held: *Held, wide: bool, x: u32) void {\n" ++
        "    held.n = if (wide) x else 0;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
    });
}

test "slice length guards and while or braceless for loops prove slice accesses in bounds" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn tail_byte(bytes: []const u8) u8 {\n" ++
        "    if (bytes.len == 0) return 0;\n\n    return bytes[bytes.len - 1];\n}\n\n" ++
        "fn drop_four(line: []const u8) []const u8 {\n" ++
        "    if (line.len < 4) return line;\n\n    return line[4..];\n}\n\n" ++
        "fn scan_while(line: []const u8) usize {\n" ++
        "    var index: usize = 0;\n\n" ++
        "    while (index < line.len) : (index += 1) {\n" ++
        "        if (line[index] == 'x') return index;\n    }\n\n" ++
        "    return 0;\n}\n\n" ++
        "fn sum_braceless(bytes: []const u8) u8 {\n" ++
        "    var total: u8 = 0;\n\n" ++
        "    for (bytes, 0..) |_, index| total +%= bytes[index];\n\n" ++
        "    return total;\n}\n\n" ++
        "fn unguarded_tail(bytes: []const u8) u8 {\n" ++
        "    return bytes[bytes.len - 1];\n}\n\n" ++
        "fn unguarded_slice(line: []const u8) []const u8 {\n" ++
        "    return line[4..];\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert bytes at entry",
        "assert line at entry",
    });
}

test "entry assertions under an if or a for count in zig and python" {
    const zig = "const Held = struct {\n    items: []const u32,\n\n" ++
        "    fn slice(held: Held) []const u32 { return held.items; }\n};\n\n" ++
        "fn guarded_call(x: u32) u32 {\n" ++
        "    if (ready()) assert(x > 0);\n\n    return x + 1;\n}\n\n" ++
        "fn guarded_block(wide: bool, x: u32) u32 {\n" ++
        "    if (wide) {\n        assert(x > 0);\n    }\n\n    return x + 1;\n}\n\n" ++
        "fn looped(held: Held) u32 {\n" ++
        "    for (held.slice()) |item| assert(item > 0);\n\n    return held.items[0];\n}\n\n" ++
        "fn impure(wide: bool, x: u32) u32 {\n" ++
        "    if (wide) {\n        work(x);\n        assert(x > 0);\n    }\n\n" ++
        "    return x + 1;\n}\n";

    const python = "def guarded(wide: bool, x: int) -> int:\n" ++
        "    if wide:\n        assert x > 0\n    return x + 1\n\n\n" ++
        "def looped(items: list[int]) -> int:\n" ++
        "    for item in items:\n        assert item > 0\n    return len(items)\n\n\n" ++
        "def impure(wide: bool, x: int) -> int:\n" ++
        "    if wide:\n        work(x)\n        assert x > 0\n    return x + 1\n";

    try expect_mentions(.zig, zig, &.{"assert x at entry"});
    try expect_mentions(.python, python, &.{"assert x at entry"});
}

test "zig concatenated format strings and tuple arguments are checked by the compiler" {
    const source = "const std = @import(\"std\");\n\n" ++
        "pub fn fail(comptime format: []const u8, arguments: anytype) void {\n" ++
        "    std.debug.print(\"error: \" ++ format ++ \"\\n\", arguments);\n}\n\n" ++
        "pub fn log(path: []const u8, arguments: anytype) void {\n" ++
        "    std.debug.print(\"{s}: {d}\\n\", .{path} ++ arguments);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig guard accepts parameters outside overflowing arithmetic and refuses those inside" {
    const source = "const Buffer = struct { bytes: [16]u8, count: usize };\n\n" ++
        "fn underflow(bytes: []const u8, cursor: usize) ?u16 {\n" ++
        "    if (bytes.len - cursor < 2) return null;\n\n" ++
        "    return bytes[cursor];\n}\n\n" ++
        "fn other_side(buffer: *const Buffer, bytes: []const u8) error{Overflow}!u8 {\n" ++
        "    if (bytes.len > buffer.bytes.len - buffer.count) return error.Overflow;\n\n" ++
        "    return bytes[0];\n}\n\n" ++
        "fn scaled(x: u32, size: u32) ?u32 {\n" ++
        "    if (x >= size * 2) return null;\n\n" ++
        "    return x + size;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert bytes, cursor at entry",
        "assert size at entry",
    });
}

test "zig integer aliases c_int anytype and narrow integers resolve width consistently" {
    const source = "const Milliseconds = u32;\nconst Byte = u8;\n\n" ++
        "const Box = struct {\n" ++
        "    ms: Milliseconds, raw: c_int, byte: Byte, bits: u4, small: i8,\n\n" ++
        "    fn check(box: Box) bool {\n        assert(box.ms > 0);\n" ++
        "        assert(box.raw > 0);\n\n        return box.ms == 1;\n    }\n};\n\n" ++
        "fn store_alias(box: *Box, ms: Milliseconds) void {\n    box.ms = ms;\n}\n\n" ++
        "fn store_cint(box: *Box, raw: c_int) void {\n    box.raw = raw;\n}\n\n" ++
        "fn store_any(target: *u32, val: anytype) void {\n    target.* = val;\n}\n\n" ++
        "fn store_narrow(box: *Box, b: Byte, n: u4, s: i8) void {\n" ++
        "    box.byte = b;\n    box.bits = n;\n    box.small = s;\n}\n\n" ++
        "fn widen_alias(b: Byte) u32 {\n    return @as(u32, b) + 1;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert ms at entry",
        "assert raw at entry",
        "assert val at entry",
    });
}

test "zig field stores drop construction contract when every reader in the file is unlimited" {
    const open_source = "const Open = struct {\n    n: u32,\n\n" ++
        "    pub fn is_zero(open: Open) bool { return open.n == 0; }\n};\n\n" ++
        "pub fn open_field(open: *Open, x: u32) void { open.n = x; }\n" ++
        "pub fn open_deref(open: *Open, x: u32) void { open.* = .{ .n = x }; }\n" ++
        "pub fn open_local(x: u32) Open { const r: Open = .{ .n = x }; return r; }\n" ++
        "pub fn open_named(x: u32) Open { const r = Open{ .n = x }; return r; }\n" ++
        "pub fn open_return(x: u32) Open { return Open{ .n = x }; }\n";

    const limited_source = "const Limited = struct {\n    n: u32,\n\n" ++
        "    pub fn next(limited: Limited) u32 { return limited.n + 1; }\n};\n\n" ++
        "pub fn lim_field(lim: *Limited, x: u32) void { lim.n = x; }\n" ++
        "pub fn lim_deref(lim: *Limited, x: u32) void { lim.* = .{ .n = x }; }\n" ++
        "pub fn lim_local(x: u32) Limited { const r: Limited = .{ .n = x }; return r; }\n" ++
        "pub fn lim_named(x: u32) Limited { const r = Limited{ .n = x }; return r; }\n" ++
        "pub fn lim_return(x: u32) Limited { return Limited{ .n = x }; }\n";

    try testing.expect_quiet(@This(), .zig, open_source);

    try expect_mentions(.zig, limited_source, &.{
        "assert limited at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
    });
}

test "unreachable after if else orelse or braceless search loop refuses the deciding parameter" {
    const source = "const Entry = struct { n: ?u32 };\n\n" ++
        "fn after_if(x: u32) u32 {\n    if (x == 3) return 1;\n    unreachable;\n}\n\n" ++
        "fn else_unreach(x: ?u32) u32 {\n    return if (x) |n| n else unreachable;\n}\n\n" ++
        "fn orelse_unreach(entry: Entry) u32 {\n    return entry.n orelse unreachable;\n}\n\n" ++
        "fn braceless_loop(xs: []const u32, wanted: u32) u32 {\n" ++
        "    for (xs) |x| if (x == wanted) return 1;\n    unreachable;\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert x at entry",
        "assert x at entry",
        "assert entry at entry",
        "assert xs, wanted at entry",
    });
}

test "trivial entry assertions do not satisfy TS022 in zig or python" {
    const zig = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn max_int(index: u32) u32 {\n" ++
        "    assert(index <= std.math.maxInt(u32));\n\n    return index + 1;\n}\n\n" ++
        "fn non_neg(index: usize) usize {\n" ++
        "    assert(index >= 0);\n\n    return index + 1;\n}\n\n" ++
        "fn self_cmp(index: u32) u32 {\n" ++
        "    assert(index == index);\n\n    return index + 1;\n}\n\n" ++
        "fn len_non_neg(xs: []const u8) u8 {\n" ++
        "    assert(xs.len >= 0);\n\n    return xs[0];\n}\n\n" ++
        "fn true_or(index: u32) u32 {\n" ++
        "    assert(true or index > 0);\n\n    return index + 1;\n}\n\n" ++
        "fn mixed_and(index: u32, count: u32) u32 {\n" ++
        "    assert(index >= 0 and count > 0);\n\n    return index + count;\n}\n\n" ++
        "fn signed_ok(index: i32) i32 {\n" ++
        "    assert(index >= 0);\n\n    return index + 1;\n}\n\n" ++
        "fn float_nan_ok(x: f64) f64 {\n" ++
        "    assert(x == x);\n\n    return x + 1.0;\n}\n";

    const python = "def self_is(index: int) -> int:\n" ++
        "    assert index is index\n    return index\n\n\n" ++
        "def self_eq(index: int) -> int:\n    assert index == index\n    return index\n\n\n" ++
        "def len_non_neg(xs: list[int]) -> int:\n    assert len(xs) >= 0\n    return xs[0]\n\n\n" ++
        "def true_or(index: int) -> int:\n    assert True or index > 0\n    return index\n\n\n" ++
        "def real_len(xs: list[int]) -> int:\n    assert len(xs) > 0\n    return xs[0]\n";

    try expect_mentions(.zig, zig, &.{
        "assert index at entry",
        "assert index at entry",
        "assert index at entry",
        "assert xs at entry",
        "assert index at entry",
        "assert index at entry",
    });

    try expect_mentions(.python, python, &.{
        "assert index at entry",
        "assert index at entry",
        "assert xs at entry",
        "assert index at entry",
    });
}

test "zig arithmetic proved safe by literal switch prongs and guards is quiet" {
    const source = "fn hex_nibble(byte: u8) ?u8 {\n" ++
        "    return switch (byte) {\n" ++
        "        '0'...'9' => byte - '0',\n" ++
        "        'a'...'f' => byte - 'a' + 10,\n" ++
        "        'A'...'F' => byte - 'A' + 10,\n" ++
        "        else => null,\n" ++
        "    };\n}\n\n" ++
        "fn dec_nonzero(x: u32) u32 {\n" ++
        "    if (x == 0) return 0;\n\n    return x - 1;\n}\n\n" ++
        "fn inc_small(x: u32) u32 {\n" ++
        "    if (x >= 10) return 0;\n\n    return x + 1;\n}\n\n" ++
        "fn sub_branch(x: u32) u32 {\n" ++
        "    return if (x > 5) x - 5 else 0;\n}\n\n" ++
        "fn sub_else(x: u32) u32 {\n" ++
        "    return if (x <= 5) 0 else (x - 5);\n}\n\n" ++
        "fn lower_nested(byte: u8) u8 {\n" ++
        "    if (byte >= 'A') {\n" ++
        "        if (byte <= 'Z') return byte + 32;\n" ++
        "    }\n\n    return byte;\n}\n\n" ++
        "fn lower_braceless(byte: u8) u8 {\n" ++
        "    if (byte >= 'A') if (byte <= 'Z') return byte + 32;\n\n" ++
        "    return byte;\n}\n\n" ++
        "fn lower_expr(byte: u8) u8 {\n" ++
        "    return if (byte >= 'A') if (byte <= 'Z') byte + 32 else byte else byte;\n}\n\n" ++
        "fn lower_or_guard(byte: u8) u8 {\n" ++
        "    if (byte < 'A' or byte > 'Z') return byte;\n\n    return byte + 32;\n}\n\n" ++
        "fn lower_and(byte: u8) u8 {\n" ++
        "    if (byte >= 'A' and byte <= 'Z') return byte + 32;\n\n    return byte;\n}\n\n" ++
        "fn multi_pattern(byte: u8) ?u8 {\n" ++
        "    return switch (byte) {\n" ++
        "        '0'...'9', 'a'...'f' => byte - '0',\n" ++
        "        else => null,\n" ++
        "    };\n}\n\n" ++
        "fn switch_else(x: u32) u32 {\n" ++
        "    return switch (x) {\n        0 => 0,\n        else => x - 1,\n    };\n}\n\n" ++
        "fn hex_escape(byte: u8) u8 {\n" ++
        "    if (byte >= 0x20 and byte <= '\\x7e') return byte - 0x20;\n\n    return 0;\n}\n\n" ++
        "fn reversed_guard(x: u32) u32 {\n" ++
        "    if (0 == x) return 0;\n\n    return x - 1;\n}\n\n" ++
        "fn right_sub(byte: u8) u8 {\n" ++
        "    if (byte > 200) return 0;\n\n    return 200 - byte;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "zig arithmetic that can still overflow or underflow under guards or prongs reports" {
    const source = "fn upper_only_sub(x: u32) u32 {\n" ++
        "    if (x > 10) return 0;\n\n    return x - 1;\n}\n\n" ++
        "fn nonzero_sub_two(x: u32) u32 {\n" ++
        "    if (x == 0) return 0;\n\n    return x - 2;\n}\n\n" ++
        "fn wrong_base(byte: u8) ?u8 {\n" ++
        "    return switch (byte) {\n        '0'...'9' => byte - 'a',\n" ++
        "        else => null,\n    };\n}\n\n" ++
        "fn overflow_prong(byte: u8) ?u8 {\n" ++
        "    return switch (byte) {\n        'a'...'z' => byte + 200,\n" ++
        "        else => null,\n    };\n}\n\n" ++
        "fn overflow_guard(x: u8) u8 {\n" ++
        "    if (x >= 255) return 0;\n\n    return x + 2;\n}\n\n" ++
        "fn lower_only_add(byte: u8) u8 {\n" ++
        "    if (byte >= 'A') return byte + 32;\n\n    return byte;\n}\n\n" ++
        "fn conj_guard(x: u32, ready: bool) u32 {\n" ++
        "    if (x == 0 and ready) return 0;\n\n    return x - 1;\n}\n\n" ++
        "fn div_by_narrowed(x: u32) u32 {\n" ++
        "    if (x == 0) return 0;\n\n    return 100 / (x - 1);\n}\n\n" ++
        "fn mid_underflow(x: u8) u8 {\n" ++
        "    if (x >= 10) return 0;\n\n    return x - 10 + 10;\n}\n\n" ++
        "fn else_unsafe(x: u32) u32 {\n" ++
        "    return if (x == 5) 0 else (x - 5);\n}\n\n" ++
        "fn bad_cast_narrowed(x: u32) u8 {\n" ++
        "    if (x == 0) return 0;\n\n    return @intCast(x - 1);\n}\n";

    try expect_mentions(.zig, source, &.{
        "assert x at entry",
        "assert x at entry",
        "assert byte at entry",
        "assert byte at entry",
        "assert x at entry",
        "assert byte at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
    });
}

test "zig wide integer whole stores accept unless a declaring file reader refuses" {
    const source = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "const Key = struct {\n    hash: u64,\n\n" ++
        "    pub fn init(hash: u64) Key {\n        return .{ .hash = hash };\n    }\n};\n\n" ++
        "fn set(out: *u64, hash: u64) void {\n    out.* = hash;\n}\n\n" ++
        "fn external_named(hash: u64) ExternalKey {\n" ++
        "    return ExternalKey{ .hash = hash };\n}\n\n" ++
        "fn external_anon(hash: u64) ExternalKey {\n" ++
        "    return .{ .hash = hash };\n}\n\n" ++
        "fn store_arith(out: *u64, hash: u64) void {\n    out.* = hash + 1;\n}\n\n" ++
        "fn trivial_max(hash: u64) u64 {\n" ++
        "    assert(hash <= std.math.maxInt(u64));\n\n    return hash + 1;\n}\n\n" ++
        "const Guarded = struct {\n    value: u64,\n\n" ++
        "    pub fn init(value: u64) Guarded {\n        return .{ .value = value };\n    }\n\n" ++
        "    pub fn next(guarded: Guarded) u64 {\n        return guarded.value + 1;\n    }\n};\n";

    try expect_mentions(.zig, source, &.{
        "assert hash at entry",
        "assert hash at entry",
        "assert value at entry",
        "assert guarded at entry",
    });
}

test "a same-file extern function call accepts every argument" {
    const source = "extern fn foreign_remove(index: usize) void;\n\n" ++
        "const Box = struct {\n    extern fn foreign_close(handle: c_int) c_int;\n\n" ++
        "    pub fn close(handle: c_int) c_int {\n        return foreign_close(handle);\n    }\n" ++
        "};\n\npub fn remove(index: usize) void {\n    foreign_remove(index);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig guard holding a comment still checks its parameter" {
    const quiet = "var table: [8]u32 = undefined;\n\n" ++
        "fn above(count: u32) !u32 {\n" ++
        "    if (count > 4) {\n        // Too many.\n        return error.TooMany;\n    }\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn after(count: u32) !u32 {\n" ++
        "    if (count > 4) {\n        return error.TooMany;\n        // Too many.\n    }\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn same_line_after(count: u32) !u32 {\n" ++
        "    if (count > 4) {\n        return error.TooMany; // Too many.\n    }\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn after_brace(count: u32) !u32 {\n" ++
        "    if (count > 4) { // Too many.\n        return error.TooMany;\n    }\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn next_line(count: u32) !u32 {\n" ++
        "    if (count > 4) // Too many.\n        return error.TooMany;\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn one_line(count: u32) !u32 {\n" ++
        "    if (count > 4) return error.TooMany; // Too many.\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn comptime_comment(comptime count: u32) u32 {\n" ++
        "    if (count > 4) { // Too many.\n        @compileError(\"too many\");\n    }\n\n" ++
        "    return table[count];\n}\n\n" ++
        "fn comment_mentions_else(bytes: []const u8) u8 {\n" ++
        "    if (bytes.len == 0) { // empty, else read last\n        return 0;\n    }\n\n" ++
        "    return bytes[bytes.len - 1];\n}\n";

    const reported = "var table: [8]u32 = undefined;\n\n" ++
        "fn else_with_comment(count: u32) !u32 {\n" ++
        "    if (count > 4) {\n        // Too many.\n" ++
        "        return error.TooMany;\n    } else {\n" ++
        "        // Still uses count.\n        return table[count];\n    }\n}\n\n" ++
        "fn else_unreachable_comment(x: ?u32) u32 {\n" ++
        "    if (x) |v| {\n        return v;\n    } else {\n" ++
        "        // Impossible.\n        unreachable;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert count at entry",
        "assert x at entry",
    });
}

test "a zig std function called through a direct or chained alias accepts its arguments" {
    const quiet = "const std = @import(\"std\");\n" ++
        "const mem = std.mem;\n" ++
        "const eql = std.mem.eql;\n" ++
        "const chained_eql = mem.eql;\n" ++
        "const order = std.math.order;\n" ++
        "const isDigit = std.ascii.isDigit;\n" ++
        "const writeInt = std.mem.writeInt;\n" ++
        "const chained_write = mem.writeInt;\n" ++
        "const direct_mem = @import(\"std\").mem;\n" ++
        "const startsWith = std.mem.startsWith;\n\n" ++
        "fn eq_direct(bytes: []const u8) bool {\n" ++
        "    return eql(u8, bytes, \"a\");\n}\n\n" ++
        "fn eq_chained(bytes: []const u8) bool {\n" ++
        "    return chained_eql(u8, bytes, \"a\");\n}\n\n" ++
        "fn eq_local(bytes: []const u8) bool {\n" ++
        "    const local_eql = std.mem.eql;\n\n" ++
        "    return local_eql(u8, bytes, \"a\");\n}\n\n" ++
        "fn eq_import(bytes: []const u8) bool {\n" ++
        "    return direct_mem.eql(u8, bytes, \"a\");\n}\n\n" ++
        "fn ordered(a: u32, b: u32) std.math.Order {\n" ++
        "    return order(a, b);\n}\n\n" ++
        "fn digit(byte: u8) bool {\n" ++
        "    return isDigit(byte);\n}\n\n" ++
        "fn write_module(buf: *[4]u8, value: u32) void {\n" ++
        "    mem.writeInt(u32, buf, value, .little);\n}\n\n" ++
        "fn write_direct(buf: *[4]u8, value: u32) void {\n" ++
        "    writeInt(u32, buf, value, .little);\n}\n\n" ++
        "fn write_chained(buf: *[4]u8, value: u32) void {\n" ++
        "    chained_write(u32, buf, value, .little);\n}\n\n" ++
        "fn strip_alias(rest: []const u8) []const u8 {\n" ++
        "    if (startsWith(u8, rest, \"::\")) return rest[2..];\n\n" ++
        "    return rest;\n}\n";

    const reported = "const std = @import(\"std\");\n" ++
        "const mem = std.mem;\n" ++
        "const writeInt = std.mem.writeInt;\n\n" ++
        "fn bad_target(target: *[8]u8, offset: usize) void {\n" ++
        "    mem.writeInt(u32, target[offset..][0..4], 1, .little);\n}\n\n" ++
        "fn bad_direct_target(target: *[8]u8, offset: usize) void {\n" ++
        "    writeInt(u32, target[offset..][0..4], 1, .little);\n}\n\n" ++
        "fn mutable_alias(bytes: []const u8) bool {\n" ++
        "    var f = std.mem.eql;\n" ++
        "    f = std.mem.eql;\n\n" ++
        "    return f(u8, bytes, \"a\");\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert offset at entry",
        "assert offset at entry",
        "assert bytes at entry",
    });
}

test "std debug assert matches its alias in comptime statements and branches" {
    const quiet = "const std = @import(\"std\");\n" ++
        "const assert = std.debug.assert;\n" ++
        "const debug = std.debug;\n" ++
        "const check = debug.assert;\n\n" ++
        "const Code = struct {\n    n: u32,\n\n" ++
        "    fn has_errors(code: Code) bool {\n        assert(code.n < 10);\n\n" ++
        "        return code.n > 0;\n    }\n};\n\n" ++
        "fn is_bad(x: u32) bool {\n    assert(x < 10);\n\n    return x > 0;\n}\n\n" ++
        "fn comptime_full(comptime text: []const u8) usize {\n" ++
        "    const output = text ++ \"\";\n" ++
        "    comptime std.debug." ++ "assert(output[output.len] == 0);\n\n" ++
        "    return output.len;\n}\n\n" ++
        "fn comptime_debug(comptime text: []const u8) usize {\n" ++
        "    const output = text ++ \"\";\n" ++
        "    comptime debug.assert(output[output.len] == 0);\n\n" ++
        "    return output.len;\n}\n\n" ++
        "fn comptime_chained(comptime text: []const u8) usize {\n" ++
        "    const output = text ++ \"\";\n" ++
        "    comptime check(output[output.len] == 0);\n\n" ++
        "    return output.len;\n}\n\n" ++
        "fn branch_full(code: Code, flag: bool) u32 {\n" ++
        "    if (flag) {\n" ++
        "        std.debug." ++ "assert(code.has_errors());\n\n" ++
        "        return 1;\n    } else {\n        return 0;\n    }\n}\n\n" ++
        "fn branch_debug(code: Code, flag: bool) u32 {\n" ++
        "    if (flag) {\n" ++
        "        debug.assert(code.has_errors());\n\n" ++
        "        return 1;\n    } else {\n        return 0;\n    }\n}\n\n" ++
        "fn branch_chained(code: Code, flag: bool) u32 {\n" ++
        "    if (flag) {\n" ++
        "        check(code.has_errors());\n\n" ++
        "        return 1;\n    } else {\n        return 0;\n    }\n}\n\n" ++
        "fn branch_scalar_full(code: u32, flag: bool) u32 {\n" ++
        "    if (flag) {\n" ++
        "        std.debug." ++ "assert(is_bad(code));\n\n" ++
        "        return 1;\n    } else {\n        return 0;\n    }\n}\n\n" ++
        "fn entry_chained(x: u32) u32 {\n" ++
        "    check(x > 0);\n\n" ++
        "    return x + 1;\n}\n";

    const reported = "const std = @import(\"std\");\n" ++
        "const debug = std.debug;\n" ++
        "const check = debug.assert;\n\n" ++
        "fn late_full(x: u32) u32 {\n" ++
        "    const y = x;\n" ++
        "    std.debug." ++ "assert(x > 0);\n\n" ++
        "    return y;\n}\n\n" ++
        "fn trivial_chained(x: u32) u32 {\n" ++
        "    check(x >= 0);\n\n" ++
        "    return x + 1;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert x at entry",
        "assert x at entry",
    });
}

test "swapped comparisons in zig guards and while loops match the forward order" {
    const quiet = "const std = @import(\"std\");\n\n" ++
        "const Held = struct {\n    count: u16,\n};\n\n" ++
        "const Hash = struct {\n    sum: u8,\n};\n\n" ++
        "fn entry(v: u8) u8 {\n    return v;\n}\n\n" ++
        "fn cast_le(held: *Held, count_new: u32, count_max: u32) !void {\n" ++
        "    if (count_new <= count_max) {\n" ++
        "        held.count = @intCast(count_new);\n    } else {\n" ++
        "        return error.Overflow;\n    }\n}\n\n" ++
        "fn cast_ge(held: *Held, count_new: u32, count_max: u32) !void {\n" ++
        "    if (count_max >= count_new) {\n" ++
        "        held.count = @intCast(count_new);\n    } else {\n" ++
        "        return error.Overflow;\n    }\n}\n\n" ++
        "fn cast_gt(held: *Held, count_new: u32, count_max: u32) !void {\n" ++
        "    if (count_max > count_new) {\n" ++
        "        held.count = @intCast(count_new);\n    } else {\n" ++
        "        return error.Overflow;\n    }\n}\n\n" ++
        "fn while_lt(hash: *Hash, bytes: []const u8) void {\n" ++
        "    var index: usize = 0;\n\n" ++
        "    while (index < bytes.len) : (index += 1) {\n" ++
        "        hash.sum = entry(hash.sum ^ bytes[index]);\n    }\n}\n\n" ++
        "fn while_gt(hash: *Hash, bytes: []const u8) void {\n" ++
        "    var index: usize = 0;\n\n" ++
        "    while (bytes.len > index) : (index += 1) {\n" ++
        "        hash.sum = entry(hash.sum ^ bytes[index]);\n    }\n}\n\n" ++
        "fn while_prev_swapped(bytes: []const u8) u8 {\n" ++
        "    var index: usize = 0;\n    var last: u8 = 0;\n\n" ++
        "    while (bytes.len > index) : (index += 1) {\n" ++
        "        if (0 < index) {\n            last = bytes[index - 1];\n        }\n    }\n\n" ++
        "    return last;\n}\n\n" ++
        "fn while_continue_swapped(bytes: []const u8) u8 {\n" ++
        "    var index: usize = 0;\n    var last: u8 = 0;\n\n" ++
        "    while (bytes.len > index) : (index += 1) {\n" ++
        "        if (0 == index) continue;\n\n        last = bytes[index - 1];\n    }\n\n" ++
        "    return last;\n}\n\n" ++
        "fn max_int_swapped(max: u32) u32 {\n" ++
        "    if (std.math.maxInt(u32) == max) return 0;\n\n" ++
        "    return max + 1;\n}\n";

    const reported = "const Held = struct {\n    count: u16,\n};\n\n" ++
        "fn unguarded_cast(held: *Held, count_new: u32) void {\n" ++
        "    held.count = @intCast(count_new);\n}\n\n" ++
        "fn while_ge_oob(bytes: []const u8) u8 {\n" ++
        "    var index: usize = 0;\n    var sum: u8 = 0;\n\n" ++
        "    while (bytes.len >= index) : (index += 1) {\n" ++
        "        sum +%= bytes[index];\n    }\n\n" ++
        "    return sum;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert count_new at entry",
        "assert bytes at entry",
    });
}

test "parameter names inside zig string literals are not assertions or mentions" {
    const quiet = "const std = @import(\"std\");\n" ++
        "const assert = std.debug.assert;\n\n" ++
        "const Item = struct {\n    offset: u32,\n};\n\n" ++
        "fn has_offset(offset: u32) bool {\n" ++
        "    comptime assert(@hasField(Item, \"offset\"));\n\n" ++
        "    return offset == 0;\n}\n\n" ++
        "fn call_has_offset(offset: u32) bool {\n" ++
        "    return has_offset(offset);\n}\n\n" ++
        "fn note(message: []const u8) void {\n" ++
        "    assert(message.len > 0);\n}\n\n" ++
        "fn note_two(message: []const u8, value: u32) bool {\n" ++
        "    assert(message.len > 0);\n\n" ++
        "    return value == 0;\n}\n\n" ++
        "fn panicking(offset: u32, bad: bool) bool {\n" ++
        "    if (bad) @panic(\"the offset is wrong\");\n\n" ++
        "    return offset == 0;\n}\n\n" ++
        "fn panicking_length(offset: u32, bad: bool) bool {\n" ++
        "    if (bad) @panic(\"the length is wrong\");\n\n" ++
        "    return offset == 0;\n}\n\n" ++
        "fn printing(offset: u32) bool {\n" ++
        "    std.debug.print(\"offset\", .{});\n\n" ++
        "    return offset == 0;\n}\n\n" ++
        "fn noting(offset: u32) bool {\n" ++
        "    note(\"offset\");\n\n" ++
        "    return offset == 0;\n}\n\n" ++
        "fn noting_both(offset: u32) bool {\n" ++
        "    return note_two(\"offset\", offset);\n}\n";

    const reported = "const std = @import(\"std\");\n" ++
        "const assert = std.debug.assert;\n\n" ++
        "const Item = struct {\n    offset: u32,\n};\n\n" ++
        "fn partial_item(offset: u32) u32 {\n" ++
        "    comptime assert(@hasField(Item, \"offset\"));\n\n" ++
        "    return offset + 1;\n}\n\n" ++
        "fn checked_callee(offset: u32) bool {\n" ++
        "    assert(offset > 0);\n\n" ++
        "    return offset == 0;\n}\n\n" ++
        "fn unchecked_caller(offset: u32) bool {\n" ++
        "    return checked_callee(offset);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert offset at entry",
        "assert offset at entry",
    });
}

test "implication if assertions cover parameters in their condition in zig and python" {
    const zig_quiet = "const std = @import(\"std\");\n" ++
        "const assert = std.debug.assert;\n\n" ++
        "const Frame = struct {\n    waiting: bool,\n};\n\n" ++
        "fn range_single(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from <= to) assert(to < total);\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn range_block(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from <= to) {\n        assert(to < total);\n    }\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn range_else(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from <= to) assert(to < total) else assert(from < total);\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn optional_cond(frame: *const Frame, answer: ?u32) u32 {\n" ++
        "    if (answer != null) assert(frame.waiting);\n\n" ++
        "    return answer.? + 1;\n}\n\n" ++
        "fn optional_capture(answer: ?u32) u32 {\n" ++
        "    if (answer) |value| assert(value > 0);\n\n" ++
        "    return answer.? + 1;\n}\n";

    const zig_reported = "const std = @import(\"std\");\n" ++
        "const assert = std.debug.assert;\n\n" ++
        "const Holder = struct {\n    from: u32,\n};\n\n" ++
        "fn no_assert(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from <= to) work();\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn trivial_body(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from <= to) assert(true);\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn trivial_cond(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from >= 0) assert(to < total);\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn else_works(from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (from <= to) assert(to < total) else work();\n\n" ++
        "    return total - from;\n}\n\n" ++
        "fn member_dot(holder: *const Holder, from: u32, to: u32, total: u32) u32 {\n" ++
        "    if (holder.from > 0) assert(to < total);\n\n" ++
        "    return total - from;\n}\n";

    const py_quiet = "def span(start: int, stop: int, total: int) -> int:\n" ++
        "    if start <= stop:\n        assert stop < total\n    return total - start\n\n\n" ++
        "def span_inline(start: int, stop: int, total: int) -> int:\n" ++
        "    if start <= stop: assert stop < total\n    return total - start\n\n\n" ++
        "def span_else(start: int, stop: int, total: int) -> int:\n" ++
        "    if start <= stop:\n        assert stop < total\n" ++
        "    else:\n        assert start < total\n    return total - start\n";

    const py_reported = "def no_assert(start: int, stop: int) -> int:\n" ++
        "    if start <= stop:\n        work()\n    return stop - start\n\n\n" ++
        "def else_works(start: int, stop: int, total: int) -> int:\n" ++
        "    if start <= stop:\n        assert stop < total\n" ++
        "    else:\n        work()\n    return total - start\n";

    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try expect_mentions(.zig, zig_reported, &.{
        "assert from, total at entry",
        "assert from, total at entry",
        "assert from at entry",
        "assert from, total at entry",
        "assert from at entry",
    });
    try testing.expect_quiet(@This(), .python, py_quiet);
    try expect_mentions(.python, py_reported, &.{
        "assert start, stop at entry",
        "assert start, stop, total at entry",
    });
}

fn imported_by_scan(context: *const Context, text: []const u8) TypeMemo.Imported {
    assert(context.front.language == .python);
    assert(text.len > 0);

    const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
    var origins = context.origins_of(text[0..dot]);
    var buffer: [qualified_bytes_max]u8 = undefined;
    var imported: TypeMemo.Imported = .none;

    for (0..context.source.len) |_| {
        const origin = origins.next() orelse break;
        const qualified = origin.qualified(text[dot..], &buffer) orelse continue;
        const typing = python_typing_kind_exact(qualified);

        imported.enum_base = imported.enum_base or scan.word_in(&python_enum_bases, qualified);
        imported.exempt = imported.exempt or names_an_exempt_type(context, qualified);
        imported.none_type = imported.none_type or std.mem.eql(u8, qualified, "types.NoneType");
        if (imported.typing == .other) imported.typing = typing;
    }

    return imported;
}

test "what the imports say of a python type is what a scan of them finds" {
    const source =
        \\import types as kinds
        \\import typing
        \\import typing as spelled
        \\from typing import Optional as Maybe, Union
        \\from typing_extensions import Final
        \\from other import Final, Maybe, Nothing
        \\from types import NoneType as Nothing
        \\from enum import Enum as Base
        \\from local import Base
        \\from django.db import models
        \\from typing import Literal as Base
        \\from typing import Any as Anything
        \\from other import Request
        \\from django.http import HttpRequest as Request
        \\from django import http
        \\
    ;

    const texts = [_][]const u8{
        "Anything",
        "Base",
        "Final",
        "Held",
        "Maybe",
        "Maybe.First",
        "Nothing",
        "Request",
        "Union",
        "http.HttpRequest",
        "http.HttpResponse",
        "kinds.CodeType",
        "kinds.NoneType",
        "models.Model",
        "models.TextChoices",
        "spelled.Literal",
        "typing",
        "typing.Literal",
    };

    var fixture: testing.Fixture = undefined;
    try fixture.init(.python, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var counts: struct { enum_base: u32, exempt: u32, none_type: u32, typing: u32 } = .{
        .enum_base = 0,
        .exempt = 0,
        .none_type = 0,
        .typing = 0,
    };

    for (0..3) |_| {
        for (texts) |text| {
            const expected = imported_by_scan(context, text);
            const imported = python_imported_type(context, text);

            try std.testing.expectEqual(expected, imported);

            counts.enum_base += @intFromBool(imported.enum_base);
            counts.exempt += @intFromBool(imported.exempt);
            counts.none_type += @intFromBool(imported.none_type);
            counts.typing += @intFromBool(imported.typing != .other);
        }
    }

    try std.testing.expectEqual(2 * 3, counts.enum_base);
    try std.testing.expectEqual(2 * 3, counts.exempt);
    try std.testing.expectEqual(2 * 3, counts.none_type);
    try std.testing.expectEqual(5 * 3, counts.typing);
}

test {
    _ = js_parameters;
    _ = language_parameters;
    _ = @import("assert_parameters_model_test.zig");
    _ = @import("assert_parameters_test.zig");
}
