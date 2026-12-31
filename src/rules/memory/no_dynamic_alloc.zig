const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const escape_rule = @import("no_dynamic_alloc_escapes.zig");
const go_literals = @import("go_literals.zig");
const labeled_switch = @import("../labeled_switch.zig");
const language_rule = @import("no_dynamic_alloc_languages.zig");
const zig_rule = @import("no_dynamic_alloc_zig.zig");
const languages = @import("../../linter.zig").languages;
const mentions_word = language_rule.mentions_word;
const naming = @import("../naming.zig");
const odin_packages = @import("../odin_packages.zig");
const python_modules = @import("../python_modules.zig");
const python_origins = @import("../python_origins.zig");
const scan = scylla.scan;
const script_rule = @import("no_dynamic_alloc_javascript.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const CallsEdge = scylla.Calls.Edge;
const CallsFunction = scylla.Calls.Function;
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const FailureSpans = @import("failure_spans.zig");
const GoKind = scylla.go.Kind;
const ImportWords = @import("../python_import_words.zig");
const Imports = @import("../../linter.zig").Imports;
const Language = scylla.Language;
const Limits = @import("../../limits.zig");
const Namesakes = @import("namesakes.zig");
const PythonKind = scylla.python.Kind;
const PythonView = scylla.python.View;
const Range = scylla.Brackets.Range;
const Rule = scylla.Rule;
const RustKind = scylla.rust.Kind;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const StrayCalls = @import("stray_calls.zig");
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const View = scylla.View;
const Words = @import("../named_tokens.zig").Words;
const Bounds = struct { after: u32, first: u32 };
const Held = enum { number, shared };
const Marks = std.bit_set.Static(function_mark_count);
const Phase = enum(u8) { unknown, initialization, setup, chain, run };
const Side = enum { after, before };

const PathBuilder = struct {
    buffer: [alias_path_bytes_max]u8 = undefined,
    length: u32 = 0,
    overflowed: bool = false,

    fn append_segment(builder: *PathBuilder, segment: []const u8) void {
        assert(segment.len > 0);
        assert(builder.length <= alias_path_bytes_max);

        if (builder.overflowed) return;

        const separator: u32 = if (builder.length > 0) 1 else 0;
        const needed = @as(usize, separator) + segment.len;

        if (needed > alias_path_bytes_max - builder.length) {
            builder.overflowed = true;

            return;
        }

        if (separator == 1) {
            builder.buffer[builder.length] = path_dot;
            builder.length += 1;
        }

        @memcpy(builder.buffer[builder.length..][0..segment.len], segment);
        builder.length += @intCast(segment.len);
    }

    fn slice(builder: *const PathBuilder) ?[]const u8 {
        assert(builder.length <= alias_path_bytes_max);

        if (builder.overflowed) return null;
        if (builder.length == 0) return null;

        assert(builder.buffer[0] != path_dot);

        return builder.buffer[0..builder.length];
    }
};

const PathNames = struct {
    head: []const u8,
    leaf: []const u8,
};

const Phases = struct {
    lasts: [function_mark_count]u32,
    loops: Marks,
    named: Marks,
    of: [function_mark_count]Phase,
    strays: StrayCalls,

    const empty: Phases = .{
        .lasts = @splat(0),
        .loops = .empty,
        .named = .empty,
        .of = @splat(.unknown),
        .strays = .empty,
    };

    fn at(phases: *const Phases, row: u32) Phase {
        assert(row < function_mark_count);

        const phase = phases.of[row];

        if (phase == .unknown) return .run;
        return phase;
    }

    fn raise(phases: *Phases, row: u32, phase: Phase) void {
        assert(row < function_mark_count);
        assert(phase != .unknown);

        if (marked(&phases.named, row)) return;
        if (@backingInt(phase) <= @backingInt(phases.of[row])) return;

        phases.of[row] = phase;
    }
};

const PythonTail = struct {
    count: u32 = 0,
    segments: [python_path_segment_max][]const u8 = undefined,

    fn push_tokens(tail: *PythonTail, context: *const Context, tokens: []const Token) bool {
        assert(tail.count <= python_path_segment_max);
        assert(tokens.len <= context.tokens.len);

        var expect_dot = true;
        var found: [python_path_segment_max][]const u8 = undefined;
        var found_count: u32 = 0;

        for (tokens) |token| {
            if (!Token.is_significant(token.kind)) continue;

            if (expect_dot) {
                if (!token.is_punctuation(.dot)) return false;

                expect_dot = false;
            } else {
                if (token.kind != .identifier) return false;
                if (found_count == python_path_segment_max) return false;

                found[found_count] = context.text(token);
                found_count += 1;
                expect_dot = true;
            }
        }

        if (!expect_dot) return false;
        if (tail.count + found_count > python_path_segment_max) return false;

        for (0..found_count) |step| {
            tail.segments[tail.count] = found[found_count - 1 - step];
            tail.count += 1;
        }

        return true;
    }

    fn append_to(tail: *const PythonTail, builder: *PathBuilder) void {
        assert(tail.count <= python_path_segment_max);
        assert(builder.length <= alias_path_bytes_max);

        for (0..tail.count) |step| {
            builder.append_segment(tail.segments[tail.count - 1 - step]);
        }
    }
};

const EscapeBridge = struct {
    called: *Marks,
    context: *const Context,
    namesakes: *const Namesakes,
    phases: *Phases,
    scope: *TestScope,
    tracked: u32,

    pub fn has_enclosing_row(bridge: *const EscapeBridge, call: View) bool {
        assert(call.category() == .call);
        assert(bridge.tracked <= function_mark_count);

        return edge_source_of(bridge.context, call) != null;
    }

    pub fn is_instance_field(bridge: *const EscapeBridge, call: View) bool {
        assert(call.category() == .call);
        assert(bridge.tracked <= function_mark_count);

        if (!script_rule.is_script(bridge.context.front.language)) return false;
        return script_rule.in_instance_field(bridge.context, call);
    }

    pub fn is_test(bridge: *const EscapeBridge, offset: u32) bool {
        assert(offset <= bridge.context.source.len);
        assert(bridge.context.tokens.len <= std.math.maxInt(u32));

        return offset_is_test_scope(bridge.context, bridge.scope, offset);
    }

    pub fn mark_module_init(bridge: *const EscapeBridge, row: u32) void {
        assert(row < bridge.tracked);
        assert(bridge.tracked <= function_mark_count);

        mark(bridge.called, row);
        bridge.phases.raise(row, .initialization);
    }

    pub fn promote_row(bridge: *const EscapeBridge, row: u32) void {
        assert(row < bridge.tracked);
        assert(bridge.tracked <= function_mark_count);

        bridge.phases.named.unset(row);
        bridge.phases.of[row] = .run;
    }
};

const ScriptBridge = struct {
    context: *const Context,
    phases: *Phases,
    scope: *TestScope,
    script: *const script_rule.State,
    tracked: u32,

    pub fn is_run(bridge: *const ScriptBridge, node: u32) bool {
        assert(node < bridge.context.front.node_count());
        assert(bridge.tracked <= function_mark_count);

        const row = row_of(bridge.context, node) orelse return true;
        if (row >= function_mark_count) return true;
        return bridge.phases.at(row) == .run;
    }

    pub fn is_test(bridge: *const ScriptBridge, offset: u32) bool {
        assert(offset <= bridge.context.source.len);
        assert(bridge.context.tokens.len <= std.math.maxInt(u32));

        return offset_is_test_scope(bridge.context, bridge.scope, offset);
    }

    pub fn promote(bridge: *const ScriptBridge, node: u32) bool {
        assert(node < bridge.context.front.node_count());
        assert(bridge.tracked <= function_mark_count);

        const row = row_of(bridge.context, node) orelse return false;
        if (row >= bridge.tracked) return false;
        if (bridge.phases.of[row] == .run) return false;

        bridge.phases.named.unset(row);
        bridge.phases.of[row] = .run;

        return true;
    }

    pub fn propagate(bridge: *const ScriptBridge) void {
        assert(bridge.tracked <= bridge.context.tables.functions().len);
        assert(bridge.tracked <= function_mark_count);

        phases_propagate(bridge.context, bridge.phases, bridge.scope, bridge.tracked);
    }

    pub fn watched(bridge: *const ScriptBridge, offset: u32) bool {
        assert(offset <= bridge.context.source.len);
        assert(script_rule.is_script(bridge.context.front.language));

        return watched_site(bridge.context, bridge.phases, bridge.script, offset);
    }
};

const PythonGroup = struct { close: u32, open: u32 };

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"All memory must be statically allocated at startup. No memory may be " ++
                "dynamically allocated (or freed and reallocated) after initialization.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 3: \"Do not use dynamic memory allocation after " ++
                "initialization.\"",
        },
    },
    .code = "TS016",
    .default_on = false,
    .description = "Memory is reserved during initialization, so no later call can fail for " ++
        "want of it.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-dynamic-alloc",
    .severity = .warning,
    .summary = "Do not allocate on the heap after initialization",
    .url = "",
};

pub const actions_name = "actions";
const add_method = "add";
const admin_action_receivers = [_][]const u8{ "model_admin", "modeladmin", self_word };
const alias_chain_max: u32 = 4;
const alias_path_bytes_max: u32 = 256;
const allocation_method = "alloc";
const allocates_format = "{s} allocates; reserve the memory during initialization";
const ancestor_depth_max: u32 = 1_024;
const app_config_name = "AppConfig";
const append_method = "append";
const appendleft_method = "appendleft";
const argument_scan_max: u32 = 64;
const argument_slot_count: u32 = 4;
const binding_scan_max: u32 = 4_096;
const binding_words = [_][]const u8{ "const", "var" };
const callee_spelling_max: u32 = 256;
const capture_marker = "|";
const clone_method = "clone";
const condition_words = [_][]const u8{ "if", "while" };
const conversion_method = "into";
const collection_message =
    "the expression allocates a collection; reserve the memory during initialization";

const copy_method = "copy";
const create_method = "create";

const django_manager_attributes = [_][]const u8{
    "_base_manager",
    "_default_manager",
    "objects",
};

const django_queryset_endings = [_][]const u8{
    "aaggregate",
    "abulk_create",
    "acreate",
    "aearliest",
    "afirst",
    "aget",
    "aget_or_create",
    "aggregate",
    "ain_bulk",
    "aiterator",
    "alast",
    "alatest",
    "aupdate_or_create",
    "bulk_create",
    "count",
    "create",
    "earliest",
    "explain",
    "first",
    "get",
    "get_or_create",
    "in_bulk",
    "iterator",
    "last",
    "latest",
    "raw",
    "update_or_create",
};

const django_queryset_methods = [_][]const u8{
    "alias",
    "all",
    "annotate",
    "defer",
    "distinct",
    "exclude",
    "filter",
    "get_queryset",
    "none",
    "only",
    "order_by",
    "prefetch_related",
    "select_for_update",
    "select_related",
    "using",
    "values",
    "values_list",
};

const else_word = "else";
const entry_point_name = "main";
const error_group_depth_max: u32 = 16;
const error_operand_count_max: u32 = 16;
const error_set_opener = "error{";
const error_set_step_max: u32 = 64;
const error_word = "error";
const extend_method = "extend";
const extendleft_method = "extendleft";
const fixed_buffer_allocator_name = "FixedBufferAllocator";
const foreign_type_sentinel = "@";
const function_mark_count: u32 = Limits.function_count_max_default;
const generic_scan_max: u32 = 64;
const get_queryset_word = "get_queryset";
const horizontal_space = " \t";
const import_word = "@import";
const in_word = "in";
const init_method = "init";

const initialization_names = [_][]const u8{
    "__init__",
    "init",
    "main",
    "new",
    "reserve",
    "setUp",
    "setup",
};

const inlining_line_count_max: u32 = 16;
const insert_method = "insert";
const io_handle_name = "io";
const join_method = "join";
const label_words = [_][]const u8{ "case", "default" };
const literal_chain_max: u32 = 8;
const literal_run_max: u32 = 1024;
const logic_words = [_][]const u8{ "and", "or" };
const loop_pass_count_max: u32 = 64;
const loop_slot: u32 = Enclosures.slot_of(.loop).?;
const map_word = "map";
const match_slot: u32 = Enclosures.slot_of(.match).?;
const member_operator = ".";
const merge_operator = "||";
const null_word = "null";
const operand_operators = [_][]const u8{ "%", "+" };
const operand_scan_max: u32 = 16;
const orelse_word = "orelse";
const out_of_memory_name = "OutOfMemory";
const parameter_count_max = scylla.limits.parameter_count_max;
const path_dot = '.';
const prong_arrow = "=>";
const path_modules = [_][]const u8{ "ntpath", "os.path", "posixpath" };
const python_constant_words = [_][]const u8{ "False", "None", "True" };

const python_extra_allocation_functions = [_][]const u8{
    "Counter",
    "Counter.fromkeys",
    "OrderedDict",
    "OrderedDict.fromkeys",
    "builtins.bytes",
    "builtins.dict.fromkeys",
    "builtins.frozenset",
    "bytes",
    "collections.Counter",
    "collections.Counter.fromkeys",
    "collections.OrderedDict",
    "collections.OrderedDict.fromkeys",
    "collections.defaultdict",
    "collections.defaultdict.fromkeys",
    "defaultdict",
    "defaultdict.fromkeys",
    "dict.fromkeys",
    "frozenset",
};

const python_extra_allocation_methods = [_][]const u8{
    "add",
    "extend",
    "format",
    "insert",
    "setdefault",
    "update",
};

const python_initialization_names = [_][]const u8{
    "__init_subclass__",
    "__new__",
    "__post_init__",
    "__set_name__",
    "model_post_init",
};

pub const python_import_path_max: u32 = 512;
const python_path_segment_max: u32 = 8;
const python_target_depth_max: u32 = 32;
const queryset_chain_max: u32 = 32;
const queryset_type_word = "QuerySet";
const range_operator = "..";
const ready_name = "ready";
const reference_depth_max: u32 = 4;
const remap_method = "remap";
const self_word = "self";
const spread_markers = [_][]const u8{ "*", "**", "..." };
const std_testing_allocator_name = "std.testing.allocator";
const super_word = "super";
const testing_allocator_name = "testing.allocator";
const text_type_names = [_][]const u8{ "char", "str" };
const this_builtin_word = "@This";
const type_path_depth_max: u32 = 16;
const type_path_separator = "::";
const type_word = "type";
const update_method = "update";

const value_type_names = [_][]const u8{
    "Arc",
    "Range",
    "RangeFrom",
    "RangeFull",
    "RangeInclusive",
    "RangeTo",
    "RangeToInclusive",
    "Rc",
    "Weak",
};

const value_words = [_][]const u8{ "false", "null", "true", "undefined" };
const zig_allocator_methods = [_][]const u8{ "allocator", "threadSafeAllocator" };
const zig_allocator_types = [_][]const u8{ "Allocator", "mem.Allocator", "std.mem.Allocator" };

const zig_extra_allocation_functions = [_][]const u8{
    "std.json.parseFromSliceLeaky",
    "std.json.parseFromValueLeaky",
    "std.process.run",
    "std.unicode.utf8ToUtf16LeAllocZ",
    "std.zig.Ast.parse",
};

const zig_extra_allocation_methods = [_][]const u8{
    "allocRemaining",
    "rawAlloc",
    "rawRemap",
    "rawResize",
    "remap",
    "walk",
};

const zig_extra_allocation_suffixes = [_][]const u8{
    "AllocOptions",
    "AllocSentinel",
    "AllocZ",
};

const zig_non_allocating_suffixes = [_][]const u8{ "NoAlloc", "NonAlloc" };

const zig_optional_allocation_methods = [_][]const u8{
    "rawAlloc",
    "rawRemap",
    "rawResize",
    "remap",
};

const zig_type_openers = [_][]const u8{
    "anyerror",
    "anytype",
    "enum",
    "error",
    "fn",
    "opaque",
    "struct",
    "type",
    "union",
};

comptime {
    assert(Marks.bit_length == function_mark_count);
    assert(function_mark_count % 64 == 0);
}

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.tokens.len <= std.math.maxInt(u32));

    const raises = context.failure_spans();
    var phases: Phases = .empty;
    var scope: TestScope = .unbuilt;
    var script: script_rule.State = .empty;

    phases_build(context, &phases, &scope);
    language_rule.failure_spans_build(context, raises);

    const tracked: u32 = @intCast(@min(context.tables.functions().len, function_mark_count));

    const bridge: ScriptBridge = .{
        .context = context,
        .phases = &phases,
        .scope = &scope,
        .script = &script,
        .tracked = tracked,
    };

    if (script_rule.is_script(context.front.language)) {
        script = script_rule.resolve_state(context, &bridge);
    }

    assert(phases.named.count() <= context.tables.functions().len);

    calls_scan(context, sink, &phases, raises, &scope, &script);
    macros_scan(context, sink, &phases, &scope);

    if (script_rule.is_script(context.front.language)) {
        script_rule.literals_scan(context, sink, &bridge);
        script_rule.strings_scan(context, sink, &bridge);
    } else {
        literals_scan(context, sink, &phases, raises, &scope);
        strings_scan(context, sink, &phases, raises, &scope);
    }
}

fn phases_build(context: *const Context, phases: *Phases, scope: *TestScope) void {
    const functions = context.tables.functions();
    const tracked: u32 = @intCast(@min(functions.len, function_mark_count));

    assert(phases.named.count() == 0);
    assert(phases.loops.count() == 0);

    for (functions[0..tracked], 0..) |function, row| {
        const index: u32 = @intCast(row);
        const raw_name = context.span_text(function.name);

        phases.lasts[index] = context.view(function.node).span().end();

        const name = if (script_rule.is_script(context.front.language))
            script_rule.bound_name(context, function.node, raw_name) orelse continue
        else
            raw_name;

        if (!is_initialization_function(context, function.node, name)) continue;

        mark(&phases.named, index);
        phases.of[index] = if (std.mem.eql(u8, name, entry_point_name)) .chain else .initialization;
    }

    var placed: Marks = .empty;

    loops_place(context, phases, &placed);
    loops_spread(context, phases, tracked);
    lasts_place(context, phases, .{ .placed = &placed, .tracked = tracked });

    var order: [function_mark_count]u32 = undefined;
    var namesakes: Namesakes = .init(context, order[0..tracked]);

    strays_collect(context, phases, &namesakes);
    phases_spread(context, phases, scope, &namesakes);

    assert(phases.named.count() <= tracked);
}

fn is_initialization_function(context: *const Context, node: u32, name: []const u8) bool {
    assert(node < context.front.node_count());
    assert(name.len > 0);

    if (scan.word_in(&initialization_names, name)) return true;
    if (script_rule.is_initialization_function(context, node, name)) return true;
    if (context.front.language != .python) return false;
    if (scan.word_listed(&python_initialization_names, name)) return true;
    if (!std.mem.eql(u8, name, ready_name)) return false;
    return is_app_config_ready(context, node);
}

fn is_app_config_ready(context: *const Context, node: u32) bool {
    assert(node < context.front.node_count());
    assert(context.front.language == .python);

    const view = context.view(node);
    if (view.enclosing_function() != null) return false;

    const parent = view.ancestor_of(.@"struct") orelse return false;
    const container = parent.as_container() orelse return false;
    var bases = container.bases();
    if (bases.next() == null) return false;

    return naming.derives_from(context, parent, &.{app_config_name});
}

fn loops_place(context: *const Context, phases: *Phases, placed: *Marks) void {
    var loops = context.views(.loop);

    assert(placed.count() == 0);

    for (0..loops.remaining) |_| {
        const loop = loops.next() orelse break;

        loop_record(context, phases, placed, loop.span().offset);
    }

    if (context.front.language == .zig) {
        var matches = context.views(.match);

        for (0..matches.remaining) |_| {
            const match = matches.next() orelse break;
            if (!labeled_switch.match_repeats(context, match)) continue;

            loop_record(context, phases, placed, match.span().offset);
        }
    }

    assert(placed.count() == phases.loops.count());
}

fn loop_record(context: *const Context, phases: *Phases, placed: *Marks, offset: u32) void {
    assert(offset < context.source.len);
    assert(placed.count() == phases.loops.count());

    const row = owner_of(context, offset) orelse return;
    if (row >= function_mark_count) return;

    const earlier = if (marked(placed, row)) phases.lasts[row] else offset;

    phases.lasts[row] = @max(earlier, offset);
    mark(placed, row);
    mark(&phases.loops, row);
}

fn loops_spread(context: *const Context, phases: *Phases, tracked: u32) void {
    const functions = context.tables.functions();

    assert(tracked <= functions.len);

    for (0..loop_pass_count_max) |pass| {
        var spread = false;

        for (0..tracked) |step| {
            const row: u32 = @intCast(if (pass % 2 == 0) step else tracked - 1 - step);
            if (marked(&phases.loops, row)) continue;
            if (!calls_a_loop(context, phases, &functions[row])) continue;

            mark(&phases.loops, row);
            spread = true;
        }

        if (!spread) break;
    }
}

fn calls_a_loop(
    context: *const Context,
    phases: *const Phases,
    function: *const CallsFunction,
) bool {
    assert(function.node < context.front.node_count());

    for (context.tables.edges_of(function)) |edge| {
        if (inlines(context, phases, edge)) return true;
    }

    return false;
}

fn inlines(context: *const Context, phases: *const Phases, edge: CallsEdge) bool {
    assert(edge.source < context.tables.functions().len);
    assert(edge.call.offset < context.source.len);

    if (edge.target >= function_mark_count) return false;
    if (!marked(&phases.loops, edge.target)) return false;
    if (marked(&phases.named, edge.target)) return false;

    return encloses_directly(context, .{ .offset = edge.call.offset, .row = edge.source });
}

fn lasts_place(
    context: *const Context,
    phases: *Phases,
    options: struct { placed: *Marks, tracked: u32 },
) void {
    const functions = context.tables.functions();

    assert(options.tracked <= functions.len);

    for (functions[0..options.tracked], 0..) |*function, row| {
        const index: u32 = @intCast(row);

        for (context.tables.edges_of(function)) |edge| {
            if (!inlines(context, phases, edge)) continue;

            const end = edge.call.end();
            const earlier = if (marked(options.placed, index)) phases.lasts[index] else end;

            phases.lasts[index] = @max(earlier, end);
            mark(options.placed, index);
        }
    }
}

fn strays_collect(context: *const Context, phases: *Phases, namesakes: *Namesakes) void {
    var calls = context.views(.call);

    assert(namesakes.order.len <= context.tables.functions().len);
    assert(phases.strays.count == 0);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        if (phases.strays.is_full()) break;

        strays_push(context, phases, .{ .call = call, .namesakes = namesakes });
    }
}

fn strays_push(
    context: *const Context,
    phases: *Phases,
    options: struct { call: View, namesakes: *Namesakes },
) void {
    assert(options.call.category() == .call);
    assert(!phases.strays.is_full());

    const name = head_span(context, options.call) orelse return;
    const leaf = path_names(context, name).leaf;
    if (leaf.len == 0) return;

    const shape = call_shape_of(context, name);
    if (shape == .bare) return;

    const source = edge_source_of(context, options.call) orelse return;
    if (source >= function_mark_count) return;
    if (call_resolves(context, options.call, source)) return;

    const rows = options.namesakes.named(leaf);
    if (rows.count() == 0) return;

    const site: StrayCalls.Site = .{
        .call = options.call.span(),
        .rows = rows,
        .source = source,
    };

    phases.strays.reach(options.namesakes, &site, &.{
        .count = argument_count_of(context, options.call),
        .declared = receiver_declared(context, options.call),
        .inherited = receiver_inherits(context, options.call),
        .shape = shape,
        .spelled = receiver_spelled(context, options.call),
    });
}

fn argument_count_of(context: *const Context, call: View) ?u32 {
    assert(call.category() == .call);

    const offset = arguments_open(call) orelse return null;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return null;
    var count: u32 = 0;
    var start = group.first + 1;

    assert(group.first < group.last);

    for (0..argument_scan_max) |_| {
        if (start >= group.last) return count;

        const end = context.pairs.argument_end(start, group);
        const lead = significant_within(context, .{ .end = end, .start = start }) orelse {
            return count;
        };
        if (scan.word_listed(&spread_markers, context.text(context.tokens[lead]))) return null;

        count += 1;
        start = end + 1;
    }

    return null;
}

fn call_shape_of(context: *const Context, name: Span) StrayCalls.CallShape {
    assert(name.end() <= context.source.len);

    const leaf = leaf_index_of(context, name) orelse return .bare;
    const before = context.significant_before(leaf) orelse return .bare;
    const text = context.text(context.tokens[before]);
    if (std.mem.eql(u8, text, type_path_separator)) return .path;
    if (std.mem.eql(u8, text, member_operator)) return .receiver;
    return .bare;
}

fn leaf_index_of(context: *const Context, name: Span) ?u32 {
    assert(name.end() <= context.source.len);

    const first = context.lexer_index_from(name.offset);
    var depth: u32 = 0;
    var leaf: ?u32 = null;

    for (context.tokens[first..], first..) |token, index| {
        if (token.offset >= name.end()) break;

        const text = context.text(token);

        if (std.mem.eql(u8, text, "<")) {
            depth += 1;

            continue;
        }

        if (std.mem.eql(u8, text, ">")) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .identifier) leaf = @intCast(index);
    }

    if (leaf) |found| assert(found < context.tokens.len);

    return leaf;
}

fn receiver_spelled(context: *const Context, call: View) ?[]const u8 {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    const held = call.as_call() orelse return null;

    if (held.receiver()) |receiver| {
        if (context.tables.receiver_type_of(&.{ .node = call, .receiver = receiver })) |spelled| {
            const written = context.span_text(receiver.span());
            if (spelled.ptr != written.ptr) return spelled;
        }

        if (context.front.language != .zig) return null;
        return zig_receiver_type_name(context, &.{ .call = call, .receiver = receiver });
    }

    if (context.front.language != .zig) return null;
    return zig_declaration_literal_type(context, call);
}

fn zig_receiver_type_name(
    context: *const Context,
    options: *const struct { call: View, receiver: View },
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(options.call.category() == .call);
    assert(options.receiver.span().end() <= context.source.len);

    const tokens = context.tokens_in(options.receiver.span());
    if (tokens.len == 0) return null;

    const first = significant_within_slice(tokens) orelse return null;
    const text_first = context.text(tokens[first]);
    if (std.mem.eql(u8, text_first, import_word)) return foreign_type_sentinel;
    if (zig_token_is_import(context, tokens[first])) return foreign_type_sentinel;

    const leaf = zig_path_leaf_token(tokens) orelse return null;
    const text = context.text(leaf);
    if (text.len == 0) return null;
    if (std.mem.eql(u8, text, this_builtin_word)) {
        return zig_enclosing_container(context, options.call);
    }

    if (text[0] == '@') return null;

    if (binding_of_token(context, leaf)) |bound| {
        if (bound.class == .function) return null;
        if (bound.class == .parameter) return null;
    }

    if (!std.ascii.isUpper(text[0])) return null;
    return zig_type_span_leaf(context, options.receiver.span(), options.call) orelse text;
}

fn zig_enclosing_container(context: *const Context, call: View) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(call.category() == .call);

    const source = edge_source_of(context, call) orelse return null;
    const container = context.tables.functions()[source].container orelse return null;
    return context.span_text(container);
}

fn zig_declaration_literal_type(context: *const Context, call: View) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(call.category() == .call);

    const zig_call = call.zig.as_call() orelse return null;
    const callee = zig_call.callee() orelse return null;
    if (callee.kind() != .enum_literal) return null;

    var expression = call;

    for (0..alias_chain_max) |_| {
        const parent = expression.parent() orelse return null;
        if (parent != .zig) return null;

        switch (parent.zig.kind()) {
            .@"catch", .grouped_expression, .@"orelse", .@"try" => {
                expression = parent;

                continue;
            },
            .var_decl => {
                const declaration = parent.as_declaration() orelse return null;
                const value = declaration.value() orelse return null;
                if (value.index() != expression.index()) return null;

                const typed = declaration.type_of() orelse return null;
                return zig_type_span_leaf(context, typed.span(), call);
            },
            .@"return" => {
                const function = context.function_at(call.span().offset) orelse return null;
                const held = function.as_function() orelse return null;
                const returns = held.returns_span() orelse return null;
                return zig_type_span_leaf(context, returns, call);
            },
            .assign => {
                const lhs = parent.child_first() orelse return null;
                if (lhs.index() == expression.index()) return null;
                return zig_assign_target_type(context, &.{ .call = call, .lhs = lhs });
            },
            else => return null,
        }
    }

    return null;
}

fn zig_assign_target_type(
    context: *const Context,
    options: *const struct { call: View, lhs: View },
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(options.call.category() == .call);
    assert(options.lhs.span().end() <= context.source.len);

    if (zig_assign_ident_type(context, &.{
        .call = options.call,
        .lhs = options.lhs,
    })) |typed| return typed;

    const spelled = context.tables.receiver_type_of(&.{
        .node = options.call,
        .receiver = options.lhs,
    }) orelse return null;

    const written = context.span_text(options.lhs.span());
    if (spelled.ptr == written.ptr) return null;
    return spelled;
}

fn zig_assign_ident_type(
    context: *const Context,
    options: *const struct { call: View, lhs: View },
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(options.call.category() == .call);
    assert(options.lhs.span().end() <= context.source.len);

    const tokens = context.tokens_in(options.lhs.span());
    if (tokens.len != 1) return null;
    if (tokens[0].kind != .identifier) return null;

    const bound = binding_of_token(context, tokens[0]) orelse return null;
    if (bound.node >= context.front.node_count()) return null;

    const typed = context.view(bound.node).declaring_of().type_of() orelse return null;
    return zig_type_span_leaf(context, typed.span(), options.call);
}

fn zig_type_span_leaf(context: *const Context, initial: Span, call: View) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(initial.end() <= context.source.len);
    assert(call.category() == .call);

    var span = initial;

    for (0..alias_chain_max) |_| {
        const tokens = zig_type_payload_tokens(context, context.tokens_in(span));
        if (tokens.len == 0) return null;

        const first = significant_within_slice(tokens) orelse return null;
        const text_first = context.text(tokens[first]);

        if (std.mem.eql(u8, text_first, this_builtin_word)) {
            return zig_enclosing_container(context, call);
        }

        if (std.mem.eql(u8, text_first, import_word)) return foreign_type_sentinel;
        if (zig_token_is_import(context, tokens[first])) return foreign_type_sentinel;

        const leaf = zig_path_leaf_token(tokens) orelse return null;
        const text = context.text(leaf);
        if (text.len == 0) return null;
        if (text[0] == '@') return null;

        if (binding_of_token(context, leaf)) |bound| {
            if (bound.class == .parameter) return null;
            if (bound.class == .function) return null;

            if (bound.class == .constant) {
                if (zig_constant_alias_target(context, bound, span)) |next| {
                    span = next;

                    continue;
                }
            }
        }

        return text;
    }

    return null;
}

fn zig_type_payload_tokens(context: *const Context, initial: []const Token) []const Token {
    assert(context.front.language == .zig);
    assert(initial.len <= context.tokens.len);

    var tokens = initial;
    var depth: u32 = 0;
    var bang: ?usize = null;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.bang)) bang = index;
    }

    if (bang) |at| tokens = tokens[at + 1 ..];

    for (0..reference_depth_max) |_| {
        const first = significant_within_slice(tokens) orelse return tokens[0..0];

        if (std.mem.eql(u8, context.text(tokens[first]), "?")) {
            tokens = tokens[first + 1 ..];

            continue;
        }

        if (!tokens[first].is_punctuation(.paren_open)) break;

        const last = significant_before_slice(tokens) orelse break;
        if (last <= first) break;
        if (!tokens[last].is_punctuation(.paren_close)) break;

        const open = context.lexer_index_at(tokens[first].offset) orelse break;
        const close = context.pairs.partner_of(open) orelse break;
        if (context.tokens[close].offset != tokens[last].offset) break;

        tokens = tokens[first + 1 .. last];
    }

    return tokens;
}

fn zig_path_leaf_token(tokens: []const Token) ?Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var leaf: ?Token = null;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) {
                if (!token.is_punctuation(.paren_open)) return null;
            }

            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            if (depth == 0) return null;

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.dot)) continue;
        if (token.kind != .identifier) return null;

        leaf = token;
    }

    if (depth != 0) return null;
    if (leaf) |found| assert(found.kind == .identifier);

    return leaf;
}

fn zig_constant_alias_target(context: *const Context, bound: Binding, current: Span) ?Span {
    assert(context.front.language == .zig);
    assert(bound.name.end() <= context.source.len);
    assert(current.end() <= context.source.len);

    const value = binding_value_of(context, bound) orelse return null;
    if (value.as_container() != null) return null;

    const span = value.span();

    if (span.offset == current.offset) {
        if (span.length == current.length) return null;
    }

    const text = scan.trim_ascii(context.span_text(span));
    if (text.len == 0) return null;
    if (std.mem.startsWith(u8, text, import_word)) return null;
    return span;
}

fn zig_token_is_import(context: *const Context, initial: Token) bool {
    assert(context.front.language == .zig);
    assert(initial.end() <= context.source.len);

    var token = initial;

    for (0..alias_chain_max) |_| {
        if (token.kind != .identifier) return false;

        const bound = binding_of_token(context, token) orelse return false;
        if (bound.class != .constant) return false;

        const value = binding_value_of(context, bound) orelse return false;
        const text = scan.trim_ascii(context.span_text(value.span()));
        if (std.mem.startsWith(u8, text, import_word)) return true;

        const tokens = context.tokens_in(value.span());
        const first = significant_within_slice(tokens) orelse return false;
        if (tokens[first].offset == token.offset) return false;

        token = tokens[first];
    }

    return false;
}

fn significant_within_slice(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens, 0..) |token, index| {
        if (Token.is_significant(token.kind)) {
            assert(index < tokens.len);

            return index;
        }
    }

    return null;
}

fn significant_before_slice(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = tokens.len;

    for (0..tokens.len) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < tokens.len);

            return cursor;
        }
    }

    return null;
}

fn receiver_inherits(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    const receiver = held.receiver() orelse return false;
    const index = context.lexer_index_from(receiver.span().offset);
    if (index >= context.tokens.len) return false;

    return std.mem.eql(u8, context.text(context.tokens[index]), super_word);
}

fn receiver_declared(context: *const Context, call: View) ?[]const u8 {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    const held = call.as_call() orelse return null;
    const receiver = held.receiver() orelse return null;
    const span = receiver.span();
    const index = context.lexer_index_from(span.offset);
    if (index >= context.tokens.len) return null;

    const token = context.tokens[index];
    if (token.kind != .identifier) return null;
    if (token.end() != span.end()) return null;

    if (context.front.language == .zig) {
        const text = context.text(token);
        if (text.len > 0) {
            if (std.ascii.isUpper(text[0])) return null;
        }

        if (zig_token_is_import(context, token)) return null;
    }

    const declaration = context.declaration_of(span.offset) orelse return null;
    const declared = context.span_text(declaration.span());
    if (declared.len == 0) return null;

    return declared;
}

fn call_resolves(context: *const Context, call: View, source: u32) bool {
    assert(call.category() == .call);
    assert(source < context.tables.functions().len);

    const span = call.span();
    const edges = context.tables.edges_of(&context.tables.functions()[source]);
    const start = std.sort.partitionPoint(CallsEdge, edges, span.offset, edge_opens_before);

    for (edges[start..]) |edge| {
        if (edge.call.offset != span.offset) break;
        if (edge.call.length == span.length) return true;
    }

    return false;
}

fn phases_spread(
    context: *const Context,
    phases: *Phases,
    scope: *TestScope,
    namesakes: *const Namesakes,
) void {
    const functions = context.tables.functions();
    const tracked: u32 = @intCast(namesakes.order.len);
    var called: Marks = .empty;

    assert(tracked <= functions.len);

    for (functions) |*function| {
        for (context.tables.edges_of(function)) |edge| {
            if (edge.target < tracked) mark(&called, edge.target);
        }
    }

    const escape_bridge: EscapeBridge = .{
        .called = &called,
        .context = context,
        .namesakes = namesakes,
        .phases = phases,
        .scope = scope,
        .tracked = tracked,
    };

    escape_rule.collect_module_calls(context, &escape_bridge);

    for (0..tracked) |row| {
        const index: u32 = @intCast(row);
        if (marked(&phases.named, index)) continue;
        if (marked(&called, index)) continue;

        phases.of[index] = .run;
    }

    escape_rule.promote(context, &escape_bridge);
    phases_propagate(context, phases, scope, tracked);

    var had_unknown = false;

    for (0..tracked) |row| {
        const index: u32 = @intCast(row);
        if (phases.of[index] != .unknown) continue;

        phases.of[index] = .run;
        had_unknown = true;
    }

    if (had_unknown) phases_propagate(context, phases, scope, tracked);
}

fn phases_propagate(
    context: *const Context,
    phases: *Phases,
    scope: *TestScope,
    tracked: u32,
) void {
    const functions = context.tables.functions();

    assert(tracked <= functions.len);
    assert(tracked <= function_mark_count);

    for (0..loop_pass_count_max) |_| {
        var changed = false;

        for (functions) |*function| {
            for (context.tables.edges_of(function)) |edge| {
                if (phases_step(context, phases, scope, edge, tracked)) changed = true;
            }
        }

        for (phases.strays.slice()) |stray| {
            if (phases_step(context, phases, scope, stray, tracked)) changed = true;
        }

        if (!changed) break;
    }
}

fn phases_step(
    context: *const Context,
    phases: *Phases,
    scope: *TestScope,
    written: CallsEdge,
    tracked: u32,
) bool {
    assert(written.source < context.tables.functions().len);
    assert(tracked <= function_mark_count);

    if (written.target >= tracked) return false;

    const edge = edge_running(context, written) orelse return false;
    const before = phases.of[edge.target];

    if (marked(&phases.named, edge.target)) {
        if (before != .initialization) return false;
        if (!call_site_is_run(context, phases, scope, edge)) return false;

        phases.named.unset(edge.target);
        phases.of[edge.target] = .run;

        return true;
    }

    const next = site_phase(context, phases, edge);
    if (@backingInt(next) <= @backingInt(before)) return false;
    if (offset_is_test_scope(context, scope, edge.call.offset)) return false;

    phases.raise(edge.target, next);

    return phases.of[edge.target] != before;
}

fn edge_running(context: *const Context, edge: CallsEdge) ?CallsEdge {
    assert(edge.source < context.tables.functions().len);
    assert(edge.call.end() <= context.source.len);

    if (context.front.language != .python) return edge;

    const function = function_running(context, edge.call.offset) orelse return null;
    const source = row_of(context, function.index()) orelse return edge;

    return .{ .call = edge.call, .source = source, .target = edge.target };
}

fn call_site_is_run(
    context: *const Context,
    phases: *const Phases,
    scope: *TestScope,
    edge: CallsEdge,
) bool {
    assert(edge.source < context.tables.functions().len);
    assert(edge.call.end() <= context.source.len);

    const runs = runs: {
        if (edge.source >= function_mark_count) break :runs true;

        if (!encloses_directly(context, .{
            .offset = edge.call.offset,
            .row = edge.source,
        })) break :runs true;

        break :runs switch (phases.of[edge.source]) {
            .unknown, .initialization => false,
            .run => true,
            .setup => repeats_in_a_loop(context, .{
                .offset = edge.call.offset,
                .row = edge.source,
            }),
            .chain => edge.call.offset >= phases.lasts[edge.source] or
                repeats_in_a_loop(context, .{
                    .offset = edge.call.offset,
                    .row = edge.source,
                }),
        };
    };

    if (!runs) return false;
    return !offset_is_test_scope(context, scope, edge.call.offset);
}

fn offset_is_test_scope(context: *const Context, scope: *TestScope, offset: u32) bool {
    assert(offset <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const start = token_start(context, offset);

    if (start < context.tokens.len) {
        if (TestScope.nests_a_test(context, start)) return true;
    }

    return scope.covers(context, offset);
}

fn site_phase(context: *const Context, phases: *const Phases, edge: CallsEdge) Phase {
    assert(edge.source < context.tables.functions().len);
    assert(edge.call.end() <= context.source.len);

    if (!marked(&phases.named, edge.source)) return .run;

    const offset = edge.call.offset;
    const parent = phases.of[edge.source];

    if (!encloses_directly(context, .{ .offset = offset, .row = edge.source })) return .run;
    if (parent == .initialization) return .initialization;
    if (repeats_in_a_loop(context, .{ .offset = offset, .row = edge.source })) return .run;

    assert(parent == .chain);

    const last = phases.lasts[edge.source];

    if (offset >= last) return .run;
    if (edge.call.end() > last) return .run;
    if (edge.call.end() < last) return .setup;
    if (!inlines(context, phases, edge)) return .setup;

    return .chain;
}

fn row_watches(
    context: *const Context,
    phases: *const Phases,
    options: struct { offset: u32, row: u32 },
) bool {
    assert(options.offset < context.source.len);

    if (options.row >= function_mark_count) return true;

    return switch (phases.at(options.row)) {
        .unknown, .run => true,
        .initialization => false,
        .setup => repeats_in_a_loop(context, .{ .offset = options.offset, .row = options.row }),
        .chain => options.offset >= phases.lasts[options.row] or
            repeats_in_a_loop(context, .{ .offset = options.offset, .row = options.row }),
    };
}

fn repeats_in_a_loop(
    context: *const Context,
    options: struct { offset: u32, row: u32 },
) bool {
    const functions = context.tables.functions();

    assert(options.row < functions.len);
    assert(options.offset < context.source.len);

    const body = context.view(functions[options.row].node).span();

    assert(body.contains(options.offset));

    const loop = switch (context.enclosures.innermost(context.front, .{
        .offset = options.offset,
        .slot = loop_slot,
    })) {
        .absent => return repeating_switch_covers_in(context, body, options.offset),
        .found => |position| context.view(position),
        .unordered => {
            if (loop_covers_in(context, body, options.offset)) return true;
            return repeating_switch_covers_in(context, body, options.offset);
        },
    };

    assert(loop.span().contains(options.offset));

    if (body.contains(loop.span().offset)) return true;
    return repeating_switch_covers_in(context, body, options.offset);
}

fn repeating_switch_covers_in(context: *const Context, body: Span, offset: u32) bool {
    assert(body.contains(offset));
    assert(body.end() <= context.source.len);

    if (context.front.language != .zig) return false;

    var outward = context.enclosures.outward(context.front, .{
        .offset = offset,
        .slot = match_slot,
    });

    for (0..outward.positions.len + 1) |_| {
        const match = context.view(outward.next() orelse return false);
        const span = match.span();
        if (!span.contains(offset)) continue;
        if (!body.contains(span.offset)) continue;
        if (labeled_switch.match_repeats(context, match)) return true;
    }

    return false;
}

fn loop_covers_in(context: *const Context, body: Span, offset: u32) bool {
    var loops = context.views(.loop);

    assert(body.contains(offset));

    for (0..loops.remaining) |_| {
        const loop = loops.next() orelse break;
        const span = loop.span();

        if (!span.contains(offset)) continue;
        if (body.contains(span.offset)) return true;
    }

    return false;
}

fn encloses_directly(
    context: *const Context,
    options: struct { offset: u32, row: u32 },
) bool {
    const functions = context.tables.functions();

    assert(options.row < functions.len);
    assert(options.offset < context.source.len);

    const node = functions[options.row].node;

    assert(node < context.front.node_count());

    const function = function_running(context, options.offset) orelse return false;

    return declaration_of(function).index() == node;
}

fn owner_of(context: *const Context, offset: u32) ?u32 {
    assert(offset < context.source.len);

    const function = function_running(context, offset) orelse return null;

    return row_of(context, declaration_of(function).index());
}

pub fn function_running(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    var function = context.function_at(offset) orelse return null;
    if (function != .python) return function;

    for (0..ancestor_depth_max) |_| {
        const held = function.as_function() orelse return function;
        const body = held.body() orelse return function;
        if (offset >= body.span().offset) return function;

        function = function.enclosing_function() orelse return null;
    }

    return function;
}

pub fn row_of(context: *const Context, node: u32) ?u32 {
    const functions = context.tables.functions();

    assert(node < context.front.node_count());

    const held = context.tables.function_at(node) orelse return null;
    const distance = @intFromPtr(held) - @intFromPtr(functions.ptr);
    const row: u32 = @intCast(@divExact(distance, @sizeOf(CallsFunction)));

    assert(row < functions.len);
    assert(functions[row].node == node);

    return row;
}

fn marked(marks: *const Marks, row: u32) bool {
    assert(row < Marks.bit_length);

    return marks.isSet(row);
}

fn mark(marks: *Marks, row: u32) void {
    assert(row < Marks.bit_length);

    marks.set(row);

    assert(marks.isSet(row));
}

fn declaration_of(function: View) View {
    assert(function.as_function() != null);
    assert(function.index() < function.node_count());

    if (function != .odin) return function;
    if (function.category() != .lambda) return function;

    const declaration = function.ancestor_of(.function) orelse return function;
    if (declaration.span().end() != function.span().end()) return function;

    assert(declaration.span().offset <= function.span().offset);

    return declaration;
}

fn watched_offset(context: *const Context, phases: *const Phases, offset: u32) bool {
    assert(offset <= context.source.len);

    const function = function_running(context, offset) orelse return false;

    assert(function.span().contains(offset));

    const row = row_of(context, declaration_of(function).index()) orelse return true;

    return row_watches(context, phases, .{ .offset = offset, .row = row });
}

fn watched_site(
    context: *const Context,
    phases: *const Phases,
    script: *const script_rule.State,
    offset: u32,
) bool {
    assert(offset <= context.source.len);

    if (script_rule.is_script(context.front.language)) {
        if (script_rule.field_watch(context, script, offset)) |watched| return watched;
    }

    if (watched_offset(context, phases, offset)) return true;
    return script.contains(offset);
}

fn watched_call(
    context: *const Context,
    phases: *const Phases,
    script: *const script_rule.State,
    span: Span,
) bool {
    assert(span.end() <= context.source.len);
    assert(span.length > 0);

    if (watched_site(context, phases, script, span.offset)) return true;

    const row = owner_of(context, span.offset) orelse return false;
    if (row >= function_mark_count) return false;
    if (phases.at(row) != .chain) return false;

    return span.end() > phases.lasts[row];
}

fn calls_scan(
    context: *const Context,
    sink: *Sink,
    phases: *const Phases,
    raises: *const FailureSpans,
    scope: *TestScope,
    script: *const script_rule.State,
) void {
    var calls = context.views(.call);
    var spelling: [callee_spelling_max]u8 = undefined;

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const span = call.span();

        assert(call.category() == .call);

        if (!watched_call(context, phases, script, span)) continue;
        if (invokes_a_macro(context, span.offset)) continue;

        const name = head_span(context, call) orelse continue;

        assert(name.length > 0);

        if (!allocates(context, call, name, phases)) continue;
        if (uses_testing_allocator(context, call, name)) continue;
        if (uses_fixed_buffer_allocator(context, call)) continue;
        if (copies_a_value(context, call, name)) continue;
        if (takes_an_io_handle(context, call, name)) continue;
        if (cannot_run_out_of_memory(context, call, name)) continue;
        if (offset_is_test_scope(context, scope, span.offset)) continue;
        if (raises.contains(span.offset)) continue;

        const written = spelled_unwrapped(context, name, &spelling);

        sink.report_formatted(span, allocates_format, .{
            scan.utf8_or(&.{ .bytes = written, .fallback = "the call" }),
        });
    }
}

fn uses_testing_allocator(context: *const Context, call: View, name: Span) bool {
    assert(call.category() == .call);
    assert(name.end() <= context.source.len);
    assert(name.length > 0);

    if (context.front.language != .zig) return false;
    if (zig_span_is_testing_allocator(context, name)) return true;

    const offset = arguments_open(call) orelse return false;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return false;
    var start = group.first + 1;

    for (0..argument_scan_max) |_| {
        if (start >= group.last) break;

        const end = context.pairs.argument_end(start, group);
        const first = significant_within(context, .{ .end = end, .start = start });
        const last = significant_before_within(context, .{ .end = end, .start = start });

        start = end + 1;

        const open = first orelse continue;
        const close = last orelse continue;
        const span = token_span(context.tokens, .{ .first = open, .last = close });
        if (span.length == 0) continue;
        if (zig_span_is_testing_allocator(context, span)) return true;
    }

    return false;
}

fn token_span(tokens: []const Token, options: struct { first: u32, last: u32 }) Span {
    assert(options.first <= options.last);
    assert(options.last < tokens.len);

    return Span.between(.{
        .start = tokens[options.first].offset,
        .stop = tokens[options.last].end(),
    });
}

fn zig_span_is_testing_allocator(context: *const Context, initial: Span) bool {
    assert(context.front.language == .zig);
    assert(initial.end() <= context.source.len);
    assert(initial.length > 0);

    var spelling: [callee_spelling_max]u8 = undefined;
    const unwrapped = spelled_unwrapped(context, initial, &spelling);

    if (unwrapped.len > 0) {
        if (mentions_word(&.{ .text = unwrapped, .word = std_testing_allocator_name })) return true;
    }

    const tokens = context.tokens_in(initial);
    const first = significant_within_slice(tokens) orelse return false;
    var head = tokens[first];
    if (head.kind != .identifier) return false;
    if (head.end() > initial.end()) return false;

    var tail_initial_buffer: [callee_spelling_max]u8 = undefined;
    var suffix_buffers: [2][alias_path_bytes_max]u8 = undefined;
    var path_buffer: [alias_path_bytes_max]u8 = undefined;
    var target_buffer: [callee_spelling_max]u8 = undefined;
    var tail_buffer: [callee_spelling_max]u8 = undefined;
    var suffix = unwrapped_tail(context, head, initial, &tail_initial_buffer);

    for (0..alias_chain_max) |step| {
        const bound = binding_of_token(context, head) orelse {
            const resolved = join_alias_path(&path_buffer, &.{
                .head = context.text(head),
                .tail = suffix,
            }) orelse return false;

            if (resolved.len == 0) return false;
            return mentions_word(&.{ .text = resolved, .word = testing_allocator_name });
        };

        if (bound.class != .constant) return false;

        const value = binding_value_of(context, bound) orelse return false;
        const value_span = value.span();
        if (value_span.length == 0) return false;

        const target = spelled_unwrapped(context, value_span, &target_buffer);
        if (target.len == 0) return false;

        const resolved = join_alias_path(&path_buffer, &.{ .head = target, .tail = suffix }) orelse
            return false;

        if (mentions_word(&.{ .text = resolved, .word = std_testing_allocator_name })) return true;

        const value_tokens = context.tokens_in(value_span);
        const value_first = significant_within_slice(value_tokens) orelse return false;
        const head_next = value_tokens[value_first];
        if (head_next.kind != .identifier) return false;
        if (head_next.offset == head.offset) return false;
        if (head_next.end() > value_span.end()) return false;

        const tail_next = unwrapped_tail(context, head_next, value_span, &tail_buffer);

        const suffix_next = join_alias_path(&suffix_buffers[step % 2], &.{
            .head = tail_next,
            .tail = suffix,
        }) orelse return false;

        head = head_next;
        suffix = suffix_next;
    }

    return false;
}

fn unwrapped_tail(
    context: *const Context,
    head: Token,
    span: Span,
    buffer: *[callee_spelling_max]u8,
) []const u8 {
    assert(head.end() <= span.end());
    assert(span.end() <= context.source.len);

    if (head.end() == span.end()) return "";

    const tail = Span.between(.{ .start = head.end(), .stop = span.end() });
    return spelled_unwrapped(context, tail, buffer);
}

fn spelled_unwrapped(
    context: *const Context,
    name: Span,
    buffer: *[callee_spelling_max]u8,
) []const u8 {
    assert(name.end() <= context.source.len);
    assert(name.length > 0);

    const written = context.span_text(name);
    if (std.mem.findAny(u8, written, &std.ascii.whitespace) == null) return written;

    var length: usize = 0;
    var previous: ?Token = null;

    for (context.tokens_in(name)) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const gap = if (previous) |held| context.source[held.end()..token.offset] else "";
        const kept = if (std.mem.findNone(u8, gap, horizontal_space) == null) gap else "";
        const text = context.text(token);
        if (length + kept.len + text.len > buffer.len) return path_names(context, name).leaf;

        @memcpy(buffer[length..][0..kept.len], kept);
        @memcpy(buffer[length + kept.len ..][0..text.len], text);

        length += kept.len + text.len;
        previous = token;
    }

    assert(length <= buffer.len);

    return buffer[0..length];
}

fn head_span(context: *const Context, call: View) ?Span {
    assert(call.span().end() <= context.source.len);
    assert(call.category() == .call);

    if (script_rule.is_script(context.front.language)) return script_rule.head_span(context, call);

    const end = arguments_open(call) orelse return null;
    const last = token_start(context, end);
    var first = last;

    for (0..last) |_| {
        if (first == 0) break;

        const token = context.tokens[first - 1];

        if (continues_a_path(context, token)) {
            first -= 1;

            continue;
        }

        if (token.is_punctuation(.greater)) {
            first = generic_open(context, first - 1) orelse break;

            continue;
        }

        if (!context.is_path_separator(token)) break;

        first -= 1;
    }

    assert(first <= last);

    const named = for (context.tokens[first..last], first..) |token, index| {
        if (token.kind == .identifier) break index;
    } else return null;

    assert(named < last);

    if (context.front.language == .go) {
        if (language_rule.go_slice_conversion_start(context, @intCast(named))) |bracket| {
            assert(bracket < end);

            return .{ .offset = bracket, .length = end - bracket };
        }
    }

    const head = context.tokens[named].offset;

    assert(head < end);

    return .{ .offset = head, .length = end - head };
}

fn continues_a_path(context: *const Context, token: Token) bool {
    if (token.kind == .identifier) return true;
    if (!token.is_punctuation(.dot)) return false;

    const text = context.text(token);

    assert(token.kind == .punctuation);
    assert(text.len > 0);

    return std.mem.allEqual(u8, text, '.');
}

fn arguments_open(call: View) ?u32 {
    assert(call.category() == .call);

    if (paren_open_of(call)) |offset| return offset;

    var children = call.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        assert(child.index() > call.index());

        if (paren_open_of(child)) |offset| return offset;
    }

    return null;
}

fn paren_open_of(view: View) ?u32 {
    assert(view.token_start() <= view.token_end());

    var positions = view.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse return null;
        const token = view.token_at(position);

        assert(position >= view.token_start());

        if (token.is_punctuation(.paren_open)) return token.offset;
    }

    return null;
}

fn generic_open(context: *const Context, close: u32) ?u32 {
    assert(close < context.tokens.len);
    assert(context.tokens[close].is_punctuation(.greater));

    var depth: u32 = 0;
    var cursor = close;

    for (0..generic_scan_max) |_| {
        const token = context.tokens[cursor];

        if (token.is_punctuation(.greater)) depth += 1;

        if (token.is_punctuation(.less)) {
            assert(depth > 0);

            depth -= 1;

            if (depth == 0) return cursor;
        }

        if (stops_a_generic(token)) return null;
        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}

fn stops_a_generic(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const stops = switch (token.kind) {
        .block_start => true,
        .punctuation => |punctuation| switch (punctuation) {
            .paren_close, .paren_open, .semicolon => true,
            else => false,
        },
        .block_end, .comment, .identifier, .keyword, .newline, .number, .string => false,
    };

    if (stops) assert(token.kind != .identifier);

    return stops;
}

fn token_start(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    const index = std.sort.partitionPoint(Token, context.tokens, offset, opens_before);

    assert(index <= context.tokens.len);
    if (index < context.tokens.len) assert(context.tokens[index].offset >= offset);

    return @intCast(index);
}

fn opens_before(offset: u32, token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    return token.offset < offset;
}

fn allocates(context: *const Context, call: View, name: Span, phases: *const Phases) bool {
    assert(name.end() <= context.source.len);
    assert(call.category() == .call);

    const written = context.span_text(name);

    assert(written.len == name.length);

    if (script_rule.is_script(context.front.language)) {
        return script_rule.allocates_call(context, call);
    }

    if (context.front.language == .python) {
        if (python_allocates_function(context, name)) return true;
        if (!invokes_a_method(context, name)) return false;

        const leaf = path_names(context, name).leaf;
        if (!is_listed_allocation_method(context, leaf)) return false;
        return python_allocates_method(context, call, leaf);
    }

    const names = path_names(context, name);

    if (names_a_known_allocation(context, name, &names)) return true;
    if (names_an_aliased_allocation(context, call, name)) return true;

    if (names_an_allocating_variant(context, names.leaf)) {
        if (handles_a_failure(context, call)) return true;
    }

    if (passes_an_allocator_argument(context, call, names.leaf, phases)) return true;

    if (!invokes_a_method(context, name)) return false;
    if (!is_listed_allocation_method(context, names.leaf)) return false;

    if (context.front.language == .go) {
        return language_rule.go_allocates_method(context, call, names.leaf);
    }

    if (context.front.language == .rust) {
        return language_rule.rust_allocates_method(context, call, &.{
            .argument_count = argument_count_of(context, call),
            .has_argument = passes_an_argument(context, call),
            .leaf = names.leaf,
        });
    }

    if (exceeds_zig_method_arity(context, call, names.leaf)) return false;

    if (!std.mem.eql(u8, names.leaf, join_method)) return true;
    return passes_an_argument(context, call);
}

fn python_allocates_function(context: *const Context, name: Span) bool {
    assert(context.front.language == .python);
    assert(name.end() <= context.source.len);
    assert(name.length > 0);

    const start = token_start(context, name.offset);

    if (context.significant_before(start)) |before| {
        if (context.tokens[before].is_punctuation(.dot)) return false;
    }

    const tokens = context.tokens_in(name);
    const first = significant_within_slice(tokens) orelse return false;
    var head = tokens[first];
    if (head.kind != .identifier) return false;

    var tail: PythonTail = .{};
    if (!tail.push_tokens(context, tokens[first + 1 ..])) return false;

    for (0..alias_chain_max) |_| {
        const bound = binding_of_token(context, head) orelse {
            var builder: PathBuilder = .{};

            builder.append_segment(context.text(head));
            tail.append_to(&builder);

            const path = builder.slice() orelse return false;
            return is_listed_allocation_function(context, path);
        };

        switch (bound.class) {
            .import => {
                var builder: PathBuilder = .{};
                if (!python_append_import_prefix(context, &builder, bound)) return false;

                tail.append_to(&builder);

                const path = builder.slice() orelse return false;
                return is_listed_allocation_function(context, path);
            },
            .local, .constant => {
                const value = binding_value_of(context, bound) orelse return false;
                const value_tokens = context.tokens_in(value.span());
                const value_first = significant_within_slice(value_tokens) orelse return false;
                const next = value_tokens[value_first];
                if (next.kind != .identifier) return false;
                if (next.offset == head.offset) return false;
                if (!tail.push_tokens(context, value_tokens[value_first + 1 ..])) return false;

                head = next;
            },
            else => return false,
        }
    }

    return false;
}

fn python_append_import_prefix(
    context: *const Context,
    builder: *PathBuilder,
    bound: Binding,
) bool {
    assert(context.front.language == .python);
    assert(bound.class == .import);

    if (bound.node >= context.front.node_count()) return false;

    const view = context.view(bound.node);
    if (view != .python) return false;

    const alias = view.python.as_alias() orelse return false;
    const parent = alias.view.parent() orelse return false;

    switch (parent.kind()) {
        .import => {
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
            const imported = parent.as_import() orelse return false;
            if (imported.level() > 0) return false;

            python_append_from_module(context, builder, parent);

            const member = alias.view.token_first(.identifier) orelse return false;

            builder.append_segment(context.front_text(member));

            return builder.length > 0;
        },
        else => return false,
    }
}

fn python_append_from_module(
    context: *const Context,
    builder: *PathBuilder,
    import_view: PythonView,
) void {
    assert(context.front.language == .python);
    assert(import_view.kind() == .import_from);

    var positions = import_view.positions();
    var started = false;

    for (0..import_view.raw.len + 1) |_| {
        const position = positions.next() orelse break;

        switch (import_view.token_kind(position)) {
            .from_keyword => started = true,
            .import_keyword => break,
            .identifier => if (started) builder.append_segment(context.front_text(position)),
            else => {},
        }
    }
}

fn python_allocates_method(context: *const Context, call: View, leaf: []const u8) bool {
    assert(context.front.language == .python);
    assert(call.category() == .call);
    assert(leaf.len > 0);

    if (python_receiver_is_module(context, call)) return false;
    if (std.mem.eql(u8, leaf, copy_method)) return !passes_an_argument(context, call);
    if (std.mem.eql(u8, leaf, join_method)) return python_calls_string_join(context, call);

    if (std.mem.eql(u8, leaf, add_method)) return python_has_exact_positional(call, 1);
    if (std.mem.eql(u8, leaf, append_method)) return python_has_exact_positional(call, 1);
    if (std.mem.eql(u8, leaf, appendleft_method)) return python_has_exact_positional(call, 1);
    if (std.mem.eql(u8, leaf, extend_method)) return python_has_exact_positional(call, 1);
    if (std.mem.eql(u8, leaf, extendleft_method)) return python_has_exact_positional(call, 1);

    if (std.mem.eql(u8, leaf, insert_method)) return python_has_exact_positional(call, 2);

    if (std.mem.eql(u8, leaf, update_method)) {
        if (python_receiver_is_django_queryset(context, call)) return false;
        return passes_an_argument(context, call);
    }

    return language_rule.python_allocates_string_method(
        call,
        leaf,
        passes_an_argument(context, call),
    );
}

fn python_has_exact_positional(call: View, expected: u32) bool {
    assert(call == .python);
    assert(call.category() == .call);
    assert(expected > 0);
    assert(expected <= 4);

    const py_call = call.python.as_call() orelse return false;
    var keywords = py_call.keywords();
    if (keywords.next() != null) return false;

    var arguments = py_call.arguments();

    for (0..expected) |_| {
        const argument = arguments.next() orelse return false;
        if (argument.kind() == .starred) return false;
    }

    return arguments.next() == null;
}

fn python_receiver_is_module(context: *const Context, call: View) bool {
    assert(context.front.language == .python);
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    const receiver = held.receiver() orelse return false;
    const tokens = context.tokens_in(receiver.span());
    const first = significant_within_slice(tokens) orelse return false;
    if (tokens[first].kind != .identifier) return false;

    const bound = binding_of_token(context, tokens[first]) orelse return false;
    if (bound.class != .import) return false;
    if (bound.node >= context.front.node_count()) return false;

    const node = context.view(bound.node);
    if (node != .python) return false;
    if (node.python.kind() != .alias) return false;

    const import_view = node.python.parent() orelse return false;
    if (python_origins.names_origin(context, receiver.python, &path_modules)) return true;

    const segments = python_dotted_segment_count(tokens) orelse return false;

    if (import_view.kind() != .import) {
        if (segments != 1) return false;
        return python_names_a_module_file(context, node.python);
    }

    if (segments == 1) return true;

    return python_imports_dotted_module(context, context.span_text(receiver.span()));
}

fn python_names_a_module_file(context: *const Context, declaration: PythonView) bool {
    assert(context.front.language == .python);
    assert(declaration.kind() == .alias);

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;

    const parent = declaration.parent() orelse return false;
    const import = parent.as_import() orelse return false;
    const alias = declaration.as_alias() orelse return false;
    const member = alias.view.token_first(.identifier) orelse return false;
    var builder: PathBuilder = .{};

    python_append_from_module(context, &builder, parent);
    builder.append_segment(context.front_text(member));

    const module = builder.slice() orelse return false;
    var from_buffer: [python_import_path_max]u8 = undefined;
    var file_buffer: [python_modules.path_bytes_max]u8 = undefined;
    const from_file = python_import_from_path(context, imports, &from_buffer) orelse return false;

    return python_modules.file_consulted(
        imports,
        &.{ .from_file = from_file, .level = import.level(), .module = module },
        &file_buffer,
    ) != null;
}

fn python_dotted_segment_count(tokens: []const Token) ?u32 {
    assert(tokens.len <= std.math.maxInt(u32));

    var expect_ident = true;
    var count: u32 = 0;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (expect_ident) {
            if (token.kind != .identifier) return null;

            count += 1;
            expect_ident = false;
        } else {
            if (!token.is_punctuation(.dot)) return null;

            expect_ident = true;
        }
    }

    if (count == 0) return null;
    if (expect_ident) return null;

    assert(count <= tokens.len);

    return count;
}

fn python_imports_dotted_module(context: *const Context, target: []const u8) bool {
    assert(context.front.language == .python);
    assert(target.len > 0);

    var words: Words = .init(target);
    const root = words.next() orelse return false;
    if (!std.mem.startsWith(u8, target, root)) return false;

    var imports: ImportWords = .of(context, root);

    for (0..imports.words.remaining()) |_| {
        const child = imports.next() orelse return false;
        const alias = child.as_alias() orelse continue;
        const parent = child.parent() orelse continue;
        if (parent.kind() != .import) continue;
        if (alias.asname_token() != null) continue;

        const text = scan.trim_ascii(child.text(context.source));
        if (std.mem.eql(u8, text, target)) return true;
        if (text.len <= target.len) continue;
        if (!std.mem.startsWith(u8, text, target)) continue;
        if (text[target.len] == path_dot) return true;
    }

    return false;
}

fn python_receiver_is_django_queryset(context: *const Context, call: View) bool {
    assert(context.front.language == .python);
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    const receiver = held.receiver() orelse return false;
    var span = receiver.span();

    for (0..alias_chain_max) |_| {
        const start = context.lexer_index_from(span.offset);
        const end = context.lexer_index_from(span.end());
        if (start >= end) return false;

        const first = significant_within(context, .{ .end = end, .start = start }) orelse {
            return false;
        };

        const last = significant_before_within(context, .{ .end = end, .start = start }) orelse {
            return false;
        };

        if (is_django_queryset_chain(context, last)) return true;
        if (python_is_django_related_manager(context, last)) return true;
        if (first != last) return false;
        if (context.tokens[first].kind != .identifier) return false;

        const bound = binding_of_token(context, context.tokens[first]) orelse return false;
        if (python_binding_mentions_queryset(context, bound)) return true;
        if (python_binding_is_admin_queryset(context, bound)) return true;

        const value = binding_value_of(context, bound) orelse return false;
        if (value.span().offset == span.offset) return false;

        span = value.span();
    }

    return false;
}

fn python_binding_is_admin_queryset(context: *const Context, bound: Binding) bool {
    assert(context.front.language == .python);
    assert(bound.name.end() <= context.source.len);

    if (bound.class != .parameter) return false;
    if (bound.node < context.front.node_count()) {
        if (context.view(bound.node).declaring_of().type_of() != null) return false;
    }

    const function_view = context.function_at(bound.name.offset) orelse return false;
    if (function_view != .python) return false;

    const function = function_view.python.as_function() orelse return false;
    var names: [3][]const u8 = undefined;
    var count: u32 = 0;
    var is_third = false;
    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        if (count >= 3) break;

        const parameter = parameters.next() orelse break;
        const class = function.parameter_class(&parameter);
        if (class == .positional_rest) break;
        if (class == .keyword_rest) break;

        const token = parameter.view.token_at(parameter.name_token() orelse return false);

        names[count] = token.text(context.source);

        if (count == 2) {
            if (token.offset == bound.name.offset) is_third = true;
        }

        count += 1;
    }

    if (count < 3) return false;
    if (!is_third) return false;

    var decorators = function.decorators();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        var expression = (decorator.child_first() orelse continue).unwrap_parenthesized();

        if (expression.as_call()) |call| {
            expression = (call.callee() orelse continue).unwrap_parenthesized();
        }

        const leaf = python_dotted_leaf(context, expression) orelse continue;
        if (std.mem.eql(u8, leaf, "action")) return true;
    }

    if (std.mem.eql(u8, names[1], "request")) {
        if (std.mem.eql(u8, names[2], "queryset")) {
            if (scan.word_in(&admin_action_receivers, names[0])) return true;
        }
    }

    return python_function_in_admin_actions(context, function);
}

fn python_function_in_admin_actions(
    context: *const Context,
    function: scylla.python.FunctionDef,
) bool {
    assert(context.front.language == .python);
    assert(function.view.index() < context.front.node_count());

    const target_name = function.view.token_at(
        function.name_token() orelse return false,
    ).text(context.source);

    if (target_name.len == 0) return false;

    var actions = context.listed(&.{ .name = target_name, .role = .admin_action });

    for (0..actions.remaining()) |_| {
        const element = context.view(actions.next() orelse return false).python;
        const name = python_action_name(context, element) orelse continue;
        if (std.mem.eql(u8, name, target_name)) return true;
    }

    return false;
}

pub fn python_actions_at(context: *const Context, offset: u32) ?PythonView {
    assert(context.front.language == .python);
    assert(offset < context.source.len);

    for ([_]View.Category{ .assignment, .declaration }) |category| {
        const held = context.front.enclosing(category, offset) orelse continue;
        const assign = held.python.as_assign() orelse continue;
        var targets = assign.targets();
        const target = targets.next() orelse continue;
        if (target.span().offset != offset) continue;
        if (!std.mem.eql(u8, scan.trim_ascii(target.text(context.source)), actions_name)) continue;

        const body = held.python.parent() orelse continue;
        const class = (body.parent() orelse continue).as_class() orelse continue;
        const statements = class.body() orelse continue;
        if (statements.index() != body.index()) continue;

        const value = (assign.value() orelse continue).unwrap_parenthesized();

        return switch (value.kind()) {
            .list, .tuple => value,
            else => null,
        };
    }

    return null;
}

pub fn python_action_name(context: *const Context, element: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(element.index() < context.front.node_count());

    const action = element.unwrap_parenthesized();

    if (action.as_constant()) |constant| {
        if (constant.literal_class() != .text) return null;
        return constant.content_span(context.source).text(context.source);
    }

    return python_dotted_leaf(context, action);
}

fn python_dotted_leaf(context: *const Context, view: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(view.index() < context.front.node_count());

    if (view.kind() == .name_node) {
        return view.token_at(view.token_first(.identifier) orelse return null).text(context.source);
    }

    if (view.kind() != .attribute) return null;

    var identifiers = view.positions_of(.identifier);
    var last: ?u32 = null;

    for (0..identifiers.remaining) |_| last = identifiers.next() orelse break;

    return view.token_at(last orelse return null).text(context.source);
}

fn python_is_django_related_manager(context: *const Context, last: u32) bool {
    assert(context.front.language == .python);
    assert(last < context.tokens.len);

    if (context.tokens[last].kind != .identifier) return false;

    const dot = context.significant_before(last) orelse return false;
    if (!context.tokens[dot].is_punctuation(.dot)) return false;

    const attribute_name = context.text(context.tokens[last]);
    if (attribute_name.len == 0) return false;
    return context.related_managers().declares(context, attribute_name);
}

pub fn python_import_from_path(
    context: *const Context,
    imports: *Imports,
    buffer: *[python_import_path_max]u8,
) ?[]const u8 {
    assert(context.path.len > 0);
    assert(context.path.len <= std.math.maxInt(u32));

    scylla.uri.decode(&imports.located, context.path) catch |err| switch (err) {
        error.Overflow => return null,
        error.SchemeNotFile => return context.path,
    };

    const slice = imports.located.const_slice();
    if (slice.len == 0) return null;
    if (slice.len > buffer.len) return null;

    @memcpy(buffer[0..slice.len], slice);

    const copied = buffer[0..slice.len];

    assert(copied.len > 0);

    return copied;
}

fn python_binding_mentions_queryset(context: *const Context, bound: Binding) bool {
    assert(context.front.language == .python);
    assert(bound.name.end() <= context.source.len);

    if (bound.node >= context.front.node_count()) return false;

    const typed = context.view(bound.node).declaring_of().type_of() orelse return false;
    const text = context.span_text(typed.span());
    if (text.len == 0) return false;
    return mentions_word(&.{ .text = text, .word = queryset_type_word });
}

fn extra_allocation_functions(language: Language) []const []const u8 {
    assert(languages.linted_set.contains(language));

    const extra: []const []const u8 = switch (language) {
        .javascript, .typescript => &script_rule.extra_allocation_functions,
        .python => &python_extra_allocation_functions,
        .zig => &zig_extra_allocation_functions,
        else => &.{},
    };

    assert(extra.len <= 64);

    return extra;
}

fn extra_allocation_methods(language: Language) []const []const u8 {
    assert(languages.linted_set.contains(language));

    const extra: []const []const u8 = switch (language) {
        .javascript, .typescript => &script_rule.extra_allocation_methods,
        .python => &python_extra_allocation_methods,
        .zig => &zig_extra_allocation_methods,
        else => &.{},
    };

    assert(extra.len <= 64);

    return extra;
}

fn is_listed_allocation_function(context: *const Context, written: []const u8) bool {
    assert(written.len <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const functions = context.conventions.allocation_functions;
    if (context.front.language == .odin) return odin_lists(functions, written);
    if (scan.word_listed(functions, written)) return true;

    const extra = extra_allocation_functions(context.front.language);
    if (extra.len == 0) return false;
    return scan.word_listed(extra, written);
}

fn is_listed_allocation_method(context: *const Context, leaf: []const u8) bool {
    assert(leaf.len <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (scan.word_listed(context.conventions.allocation_methods, leaf)) return true;

    const extra = extra_allocation_methods(context.front.language);
    if (extra.len == 0) return false;
    return scan.word_listed(extra, leaf);
}

fn python_calls_string_join(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(context.front.language == .python);

    const py_call = call.python.as_call() orelse return passes_an_argument(context, call);
    var keywords = py_call.keywords();
    if (keywords.next() != null) return false;

    var arguments = py_call.arguments();
    const first = arguments.next() orelse return false;
    if (arguments.next() != null) return false;

    return !python_argument_is_number_or_none(first);
}

fn python_argument_is_number_or_none(argument: PythonView) bool {
    assert(argument.index() < argument.node_count());
    assert(argument.token_start() <= argument.token_end());

    if (argument.as_constant()) |constant| {
        const class = constant.literal_class();
        return class == .number or class == .none or class == .boolean;
    }

    if (argument.kind() != .unary_op) return false;

    const operand = argument.child_first() orelse return false;
    const constant = operand.as_constant() orelse return false;
    return constant.literal_class() == .number;
}

fn exceeds_zig_method_arity(context: *const Context, call: View, leaf: []const u8) bool {
    assert(call.category() == .call);
    assert(leaf.len <= context.source.len);

    if (context.front.language != .zig) return false;

    const limit = zig_rule.arity_max(leaf) orelse return false;
    const count = argument_count_of(context, call) orelse return false;

    return count > limit;
}

fn is_non_allocating_name(leaf: []const u8) bool {
    assert(leaf.len <= std.math.maxInt(u32));

    for (zig_non_allocating_suffixes) |suffix| {
        assert(suffix.len > 0);

        if (std.mem.endsWith(u8, leaf, suffix)) return true;
    }

    return false;
}

fn passes_an_allocator_argument(
    context: *const Context,
    call: View,
    leaf: []const u8,
    phases: *const Phases,
) bool {
    assert(call.category() == .call);
    assert(leaf.len <= context.source.len);

    if (context.front.language != .zig) return false;
    if (is_non_allocating_name(leaf)) return false;
    if (!handles_a_failure(context, call)) return false;

    if (!std.mem.eql(u8, leaf, init_method)) {
        if (call_resolves_in_file(context, call, phases)) return false;
    }

    const offset = arguments_open(call) orelse return false;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return false;
    var start = group.first + 1;

    for (0..argument_scan_max) |_| {
        if (start >= group.last) break;

        const end = context.pairs.argument_end(start, group);
        if (argument_is_zig_allocator(context, .{ .end = end, .start = start })) return true;

        start = end + 1;
    }

    return false;
}

fn call_resolves_in_file(context: *const Context, call: View, phases: *const Phases) bool {
    assert(call.category() == .call);
    assert(phases.strays.count <= phases.strays.edges.len);

    if (edge_source_of(context, call)) |source| {
        if (call_resolves(context, call, source)) return true;
    }

    return phases.strays.has_call(call.span());
}

fn argument_is_zig_allocator(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const first = significant_within(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    const last = significant_before_within(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    const span = token_span(context.tokens, .{ .first = first, .last = last });
    if (span.length == 0) return false;

    return span_is_zig_allocator(context, span);
}

fn span_is_zig_allocator(context: *const Context, initial: Span) bool {
    assert(initial.end() <= context.source.len);
    assert(context.front.language == .zig);

    var span = initial;

    for (0..alias_chain_max) |_| {
        if (span.length == 0) return false;
        if (zig_span_is_testing_allocator(context, span)) return false;
        if (is_fixed_buffer_expression(context, span)) return false;

        const start = context.lexer_index_from(span.offset);
        const end = context.lexer_index_from(span.end());
        if (start >= end) return false;

        const first = significant_within(context, .{ .end = end, .start = start }) orelse {
            return false;
        };

        const last = significant_before_within(context, .{ .end = end, .start = start }) orelse {
            return false;
        };

        if (allocator_call_receiver(context, .{ .first = first, .limit = last + 1 }) != null) {
            return true;
        }

        if (first < last) {
            return language_rule.zig_member_is_allocator(context, .{
                .first = first,
                .last = last,
            });
        }

        if (context.tokens[first].kind != .identifier) return false;

        const bound = binding_of_token(context, context.tokens[first]) orelse return false;

        if (zig_binding_type_text(context, bound)) |typed| {
            if (scan.word_listed(&zig_allocator_types, scan.trim_ascii(typed))) return true;
        }

        const value = binding_value_of(context, bound) orelse return false;

        if (value.span().offset == span.offset) {
            if (value.span().end() == span.end()) return false;
        }

        span = value.span();
    }

    return false;
}

fn uses_fixed_buffer_allocator(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    if (call.as_call()) |held| {
        if (held.receiver()) |receiver| {
            if (is_fixed_buffer_expression(context, receiver.span())) return true;
        }
    }

    const offset = arguments_open(call) orelse return false;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return false;
    var start = group.first + 1;
    var is_fixed = false;

    for (0..argument_scan_max) |_| {
        if (start >= group.last) break;

        const end = context.pairs.argument_end(start, group);
        if (argument_is_zig_allocator(context, .{ .end = end, .start = start })) return false;

        if (significant_within(context, .{ .end = end, .start = start })) |first| {
            if (significant_before_within(context, .{ .end = end, .start = start })) |last| {
                const span = token_span(context.tokens, .{ .first = first, .last = last });

                if (is_fixed_buffer_expression(context, span)) is_fixed = true;
            }
        }

        start = end + 1;
    }

    return is_fixed;
}

fn is_fixed_buffer_expression(context: *const Context, initial: Span) bool {
    assert(initial.end() <= context.source.len);
    assert(context.front.language == .zig);

    var span = initial;

    for (0..alias_chain_max) |_| {
        if (span.length == 0) return false;
        if (zig_rule.names_outside_parentheses(context, span, fixed_buffer_allocator_name)) {
            return true;
        }

        const start = context.lexer_index_from(span.offset);
        const end = context.lexer_index_from(span.end());
        if (start >= end) return false;

        const first = significant_within(context, .{ .end = end, .start = start }) orelse {
            return false;
        };

        const last = significant_before_within(context, .{ .end = end, .start = start }) orelse {
            return false;
        };

        if (allocator_call_receiver(context, .{ .first = first, .limit = last + 1 })) |receiver| {
            span = receiver;

            continue;
        }

        if (first != last) {
            return field_is_fixed_buffer_allocator(context, .{ .first = first, .last = last });
        }

        if (context.tokens[first].kind != .identifier) return false;

        const bound = binding_of_token(context, context.tokens[first]) orelse return false;
        if (binding_is_fixed_buffer_allocator(context, bound)) return true;

        const value = binding_value_of(context, bound) orelse return false;

        if (value.span().offset == span.offset) {
            if (value.span().end() == span.end()) return false;
        }

        span = value.span();
    }

    return false;
}

fn allocator_call_receiver(
    context: *const Context,
    options: struct { first: u32, limit: u32 },
) ?Span {
    assert(options.first <= options.limit);
    assert(options.limit <= context.tokens.len);

    const tokens = context.tokens;

    const close = significant_before_within(context, .{
        .end = options.limit,
        .start = options.first,
    }) orelse return null;

    if (!tokens[close].is_punctuation(.paren_close)) return null;

    const open = context.pairs.partner_of(close) orelse return null;
    if (open <= options.first) return null;

    const method = significant_before_within(context, .{
        .end = open,
        .start = options.first,
    }) orelse return null;

    if (tokens[method].kind != .identifier) return null;
    if (!scan.word_listed(&zig_allocator_methods, context.text(tokens[method]))) return null;

    const dot = significant_before_within(context, .{
        .end = method,
        .start = options.first,
    }) orelse return null;

    if (!tokens[dot].is_punctuation(.dot)) return null;

    const receiver_end = significant_before_within(context, .{
        .end = dot,
        .start = options.first,
    }) orelse return null;

    return token_span(tokens, .{ .first = options.first, .last = receiver_end });
}

fn binding_is_fixed_buffer_allocator(context: *const Context, bound: Binding) bool {
    assert(bound.name.end() <= context.source.len);
    assert(context.front.language == .zig);

    if (zig_rule.binding_type(context, bound)) |typed| {
        if (zig_rule.names_outside_parentheses(context, typed, fixed_buffer_allocator_name)) {
            return true;
        }
    }

    const value = binding_value_of(context, bound) orelse return false;

    return zig_rule.names_outside_parentheses(context, value.span(), fixed_buffer_allocator_name);
}

fn field_is_fixed_buffer_allocator(
    context: *const Context,
    options: struct { first: u32, last: u32 },
) bool {
    assert(options.first < options.last);
    assert(options.last < context.tokens.len);

    const tokens = context.tokens;
    if (tokens[options.last].kind != .identifier) return false;

    const dot = significant_before_within(context, .{
        .end = options.last,
        .start = options.first,
    }) orelse return false;

    if (!tokens[dot].is_punctuation(.dot)) return false;

    const types = context.field_types(context.text(tokens[options.last]));

    return types.has_a_field and types.all_fixed_buffers;
}

pub fn is_fixed_buffer_type(context: *const Context, typed: View) bool {
    assert(context.front.language == .zig);
    assert(typed.span().end() <= context.source.len);

    return zig_rule.names_outside_parentheses(
        context,
        typed.span(),
        fixed_buffer_allocator_name,
    );
}

fn binding_of_token(context: *const Context, token: Token) ?Binding {
    assert(token.end() <= context.source.len);
    assert(token.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn binding_value_of(context: *const Context, bound: Binding) ?View {
    assert(bound.name.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (bound.node >= context.front.node_count()) return null;

    const declaration = context.view(bound.node).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn zig_binding_type_text(context: *const Context, bound: Binding) ?[]const u8 {
    assert(bound.name.end() <= context.source.len);
    assert(context.front.language == .zig);

    const typed = zig_rule.binding_type(context, bound) orelse return null;

    return context.span_text(typed);
}

fn significant_before_within(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var cursor = options.end;

    for (0..options.end - options.start) |_| {
        cursor -= 1;

        if (Token.is_significant(context.tokens[cursor].kind)) {
            assert(cursor >= options.start);
            assert(cursor < options.end);

            return cursor;
        }
    }

    return null;
}

fn passes_an_argument(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const offset = arguments_open(call) orelse return true;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return true;

    assert(group.first < group.last);

    for (context.tokens[group.first + 1 .. group.last]) |token| {
        if (Token.is_significant(token.kind)) return true;
    }

    return false;
}

fn names_an_allocating_variant(context: *const Context, leaf: []const u8) bool {
    assert(leaf.len <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (is_non_allocating_name(leaf)) return false;

    for (context.conventions.allocation_suffixes) |suffix| {
        assert(suffix.len > 0);

        if (leaf.len <= suffix.len) continue;
        if (std.mem.endsWith(u8, leaf, suffix)) return true;
    }

    if (context.front.language != .zig) return false;

    for (zig_extra_allocation_suffixes) |suffix| {
        assert(suffix.len > 0);

        if (leaf.len <= suffix.len) continue;
        if (std.mem.endsWith(u8, leaf, suffix)) return true;
    }

    return false;
}

fn handles_a_failure(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const span = call.span();
    const first = token_start(context, span.offset);
    const after = context.lexer_index_from(span.end());

    assert(first <= context.tokens.len);
    assert(after <= context.tokens.len);

    if (first > 0) {
        if (context.tokens[first - 1].is_keyword(.@"try")) return true;
    }

    if (after == context.tokens.len) return false;
    return context.tokens[after].is_keyword(.except);
}

fn path_names(context: *const Context, span: Span) PathNames {
    assert(span.end() <= context.source.len);

    var depth: u32 = 0;
    var names: PathNames = .{ .head = "", .leaf = "" };

    for (context.tokens_in(span)) |token| {
        const text = context.text(token);

        if (std.mem.eql(u8, text, "<")) {
            depth += 1;

            continue;
        }

        if (std.mem.eql(u8, text, ">")) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind != .identifier) continue;

        names = .{ .head = names.leaf, .leaf = text };
    }

    if (names.head.len > 0) assert(names.leaf.len > 0);

    return names;
}

fn names_a_known_allocation(context: *const Context, name: Span, names: *const PathNames) bool {
    assert(name.end() <= context.source.len);
    assert(names.leaf.len <= name.length);

    if (context.front.language == .odin) {
        if (odin_imported_names(context, name, names)) |imported| {
            if (imported.head.len == 0) return false;
            return names_a_qualified_allocation(context, &imported);
        }
    }

    if (is_listed_allocation_function(context, context.span_text(name))) return true;
    if (names.head.len == 0) return false;
    return names_a_qualified_allocation(context, names);
}

fn odin_imported_names(
    context: *const Context,
    name: Span,
    names: *const PathNames,
) ?PathNames {
    assert(context.front.language == .odin);
    assert(names.leaf.len <= name.length);

    if (names.head.len == 0) return null;

    const start = token_start(context, name.offset);
    if (start == context.tokens.len) return null;

    const token = context.tokens[start];
    const unlisted: PathNames = .{ .head = "", .leaf = names.leaf };
    if (!std.mem.eql(u8, context.text(token), names.head)) return unlisted;

    const path = odin_packages.path_of(context, token.span()) orelse {
        if (context.front.bindings().reference_bound_named(token.span()) == null) return null;
        return unlisted;
    };

    if (!odin_packages.is_standard(path)) return unlisted;
    return .{ .head = odin_packages.name_of(path), .leaf = names.leaf };
}

fn odin_lists(entries: []const []const u8, written: []const u8) bool {
    assert(entries.len > 0);
    assert(written.len <= std.math.maxInt(u32));

    const index = std.sort.binarySearch([]const u8, entries, written, order_of_words) orelse {
        return false;
    };

    assert(std.mem.eql(u8, entries[index], written));

    return true;
}

fn order_of_words(written: []const u8, entry: []const u8) std.math.Order {
    assert(entry.len > 0);

    return std.mem.order(u8, written, entry);
}

fn names_a_qualified_allocation(context: *const Context, names: *const PathNames) bool {
    assert(names.head.len > 0);
    assert(names.leaf.len > 0);

    if (context.front.language == .odin) {
        var builder: PathBuilder = .{};

        builder.append_segment(names.head);
        builder.append_segment(names.leaf);

        const written = builder.slice() orelse return false;
        return odin_lists(context.conventions.allocation_functions, written);
    }

    if (names_qualified_in(context.conventions.allocation_functions, names)) return true;
    return names_qualified_in(extra_allocation_functions(context.front.language), names);
}

fn names_qualified_in(entries: []const []const u8, names: *const PathNames) bool {
    assert(names.head.len > 0);
    assert(names.leaf.len > 0);

    for (entries) |entry| assert(entry.len > 0);

    for (entries) |entry| {
        if (!std.mem.startsWith(u8, entry, names.head)) continue;

        const rest = entry[names.head.len..];
        const tail = separated_tail(rest) orelse continue;
        if (std.mem.eql(u8, tail, names.leaf)) return true;
    }

    return false;
}

fn separated_tail(rest: []const u8) ?[]const u8 {
    if (rest.len == 0) return null;

    if (std.mem.startsWith(u8, rest, "::")) return rest[2..];
    if (!std.mem.startsWith(u8, rest, ".")) return null;

    assert(rest.len > 0);
    assert(rest[0] == '.');

    return rest[1..];
}

fn names_an_aliased_allocation(context: *const Context, call: View, name: Span) bool {
    assert(name.end() <= context.source.len);
    assert(call.category() == .call);

    const tokens = context.tokens_in(name);
    if (tokens.len == 0) return false;
    if (tokens[0].kind != .identifier) return false;

    var head = tokens[0];
    if (head.end() > name.end()) return false;

    var suffix_buffers: [2][alias_path_bytes_max]u8 = undefined;
    var path_buffer: [alias_path_bytes_max]u8 = undefined;
    var suffix: []const u8 = context.source[head.end()..name.end()];

    for (0..alias_chain_max) |step| {
        const bound = binding_of_token(context, head) orelse return false;

        if (context.front.language == .zig) {
            if (bound.class != .constant) return false;
        }

        const value = binding_value_of(context, bound) orelse return false;
        const target = context.span_text(value.span());
        if (target.len == 0) return false;

        const resolved = join_alias_path(&path_buffer, &.{
            .head = target,
            .tail = suffix,
        }) orelse return false;

        if (is_listed_allocation_function(context, resolved)) return true;

        const leaf = trailing_segment(resolved);

        if (names_an_allocating_variant(context, leaf)) {
            if (handles_a_failure(context, call)) return true;
        }

        const value_tokens = context.tokens_in(value.span());
        if (value_tokens.len == 0) return false;
        if (value_tokens[0].kind != .identifier) return false;
        if (value_tokens[0].offset == head.offset) return false;
        if (value_tokens[0].end() > value.span().end()) return false;

        const tail_next = context.source[value_tokens[0].end()..value.span().end()];

        const suffix_next = join_alias_path(&suffix_buffers[step % 2], &.{
            .head = tail_next,
            .tail = suffix,
        }) orelse return false;

        head = value_tokens[0];
        suffix = suffix_next;
    }

    return false;
}

fn join_alias_path(
    buffer: *[alias_path_bytes_max]u8,
    options: *const struct { head: []const u8, tail: []const u8 },
) ?[]const u8 {
    assert(options.head.len <= std.math.maxInt(u32));
    assert(options.tail.len <= std.math.maxInt(u32));

    const length = options.head.len + options.tail.len;
    if (length > buffer.len) return null;

    @memcpy(buffer[0..options.head.len], options.head);
    @memcpy(buffer[options.head.len..length], options.tail);

    return buffer[0..length];
}

fn trailing_segment(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    if (std.mem.findScalarLast(u8, path, path_dot)) |dot| {
        assert(dot < path.len);

        return path[dot + 1 ..];
    }

    return path;
}

fn invokes_a_method(context: *const Context, name: Span) bool {
    assert(name.end() <= context.source.len);

    if (scan.find(&.{ .haystack = context.span_text(name), .needle = "." }) != null) return true;

    const start = token_start(context, name.offset);
    if (start == 0) return false;

    assert(start <= context.tokens.len);

    return context.tokens[start - 1].is_punctuation(.dot);
}

fn invokes_a_macro(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (!context.conventions.macros_invoke_with_bang) return false;

    const next = token_start(context, offset) + 1;
    if (next >= context.tokens.len) return false;

    assert(next > 0);

    return context.tokens[next].is_punctuation(.bang);
}

fn copies_a_value(context: *const Context, call: View, name: Span) bool {
    assert(name.end() <= context.source.len);
    assert(call.category() == .call);

    const names = path_names(context, name);

    if (std.mem.eql(u8, names.leaf, conversion_method)) {
        return receiver_holds_a_value(context, call, .number);
    }

    if (!std.mem.eql(u8, names.leaf, clone_method)) return false;
    if (indexes_a_slice(context, call)) return true;
    return receiver_holds_a_value(context, call, .shared);
}

fn indexes_a_slice(context: *const Context, call: View) bool {
    assert(call.span().end() <= context.source.len);
    assert(call.category() == .call);

    const span = call.span();
    const first = token_start(context, span.offset);
    const last = context.lexer_index_from(span.end());

    assert(first <= context.tokens.len);
    assert(last <= context.tokens.len);

    if (first == 0) return false;
    if (!context.tokens[first - 1].is_punctuation(.bracket_open)) return false;
    if (last >= context.tokens.len) return false;
    return context.tokens[last].is_punctuation(.bracket_close);
}

fn receiver_holds_a_value(context: *const Context, call: View, held: Held) bool {
    assert(call.span().end() <= context.source.len);
    assert(call.category() == .call);

    const method = call.as_call() orelse return false;
    const receiver = method.receiver() orelse return false;
    const text = receiver.text(context.source);
    if (text.len == 0) return false;

    const separator = for (0..text.len) |offset| {
        const at = text.len - 1 - offset;
        if (!scan.is_identifier_part(text[at])) break at;
    } else {
        const declaration = context.declaration_of(receiver.span().offset) orelse return false;

        return declares_a_value(context, declaration, held);
    };

    assert(separator < text.len);

    if (text[separator] != path_dot) return false;
    if (separator + 1 == text.len) return false;

    for (text[0..separator]) |byte| {
        if (byte == path_dot) continue;
        if (scan.is_ascii_whitespace(byte)) continue;
        if (!scan.is_identifier_part(byte)) return false;
    }

    return each_field_holds_a_value(context, text[separator + 1 ..], held);
}

fn each_field_holds_a_value(context: *const Context, name: []const u8, held: Held) bool {
    assert(name.len > 0);

    const fields = &context.tables.fields;
    if (fields.full()) return false;

    var found = false;

    for (fields.const_slice()) |*field| {
        if (!std.mem.eql(u8, context.span_text(field.name), name)) continue;

        const spelled = context.source[field.name.end()..];
        const colon = std.mem.findNone(u8, spelled, scan.ascii_whitespace) orelse return false;
        if (spelled[colon] != ':') return false;
        if (!spells_a_value(context, spelled[colon + 1 ..], held)) return false;

        found = true;
    }

    return found;
}

fn declares_a_value(context: *const Context, declaration: View, held: Held) bool {
    assert(declaration.span().end() <= context.source.len);

    if (declaration.type_of()) |annotation| {
        return spells_a_value(context, annotation.text(context.source), held);
    }

    if (held == .number) return false;

    const text = declaration.text(context.source);
    const assign = std.mem.findScalar(u8, text, '=') orelse return false;
    const value = text[assign + 1 ..];

    assert(value.len < text.len);

    if (scan.find(&.{ .haystack = value, .needle = range_operator }) == null) return false;
    if (std.mem.findScalar(u8, value, '[') != null) return false;
    return std.mem.findScalar(u8, value, '!') == null;
}

fn spells_a_value(context: *const Context, spelled: []const u8, held: Held) bool {
    assert(spelled.len <= context.source.len);

    const name = type_name(spelled);

    if (support.is_primitive_type(context, name)) {
        if (held == .shared) return true;
        return !scan.word_in(&text_type_names, name);
    }

    if (held == .number) return false;
    return scan.word_in(&value_type_names, name);
}

fn type_name(spelled: []const u8) []const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var text = trimmed_start(spelled);

    for (0..reference_depth_max) |_| {
        if (!std.mem.startsWith(u8, text, "&")) break;

        text = trimmed_start(text[1..]);

        if (std.mem.startsWith(u8, text, "'")) {
            text = trimmed_start(text[identifier_end(text, 1)..]);
        }

        if (std.mem.startsWith(u8, text, "mut ")) text = trimmed_start(text["mut ".len..]);
    }

    for (0..type_path_depth_max) |_| {
        const rest = text[identifier_end(text, 0)..];
        if (!std.mem.startsWith(u8, rest, type_path_separator)) break;

        text = rest[type_path_separator.len..];
    }

    const name = text[0..identifier_end(text, 0)];

    assert(name.len <= spelled.len);
    if (name.len > 0) assert(scan.is_identifier_part(name[0]));

    return name;
}

fn identifier_end(text: []const u8, start: u32) u32 {
    assert(start <= text.len);

    const end = for (text[start..], start..) |byte, index| {
        if (!scan.is_identifier_part(byte)) break index;
    } else text.len;

    assert(end >= start);
    assert(end <= text.len);

    return @intCast(end);
}

fn trimmed_start(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = std.mem.trimStart(u8, text, scan.ascii_whitespace);

    assert(trimmed.len <= text.len);
    if (trimmed.len > 0) assert(!scan.is_ascii_whitespace(trimmed[0]));

    return trimmed;
}

fn cannot_run_out_of_memory(context: *const Context, call: View, name: Span) bool {
    assert(call.span().end() <= context.source.len);
    assert(call.category() == .call);
    assert(name.end() <= context.source.len);

    if (!context.conventions.compiler_rejects_a_dropped_error) return false;
    if (resolves_past_out_of_memory(context, call)) return true;

    const span = call.span();
    const first = token_start(context, span.offset);
    const after = context.lexer_index_from(span.end());

    assert(first < after);
    assert(after <= context.tokens.len);

    if (first == 0) return false;
    if (after == context.tokens.len) return false;
    if (zig_rule.stands_as_a_statement(context, call)) return true;

    if (scan.word_listed(&zig_optional_allocation_methods, path_names(context, name).leaf)) {
        return false;
    }

    if (switches_on_named_errors(context, after)) return true;
    if (holds_no_error_union(context, call, .{ .after = after, .first = first })) return true;

    const passed = passes_into_a_call(context, call, .{
        .bounds = .{ .after = after, .first = first },
        .name = name,
    });

    if (passed) return true;
    if (!context.tokens[first - 1].is_keyword(.@"try")) return false;
    return propagates_named_errors(context, span.offset);
}

fn passes_into_a_call(
    context: *const Context,
    call: View,
    options: struct { bounds: Bounds, name: Span },
) bool {
    assert(call.category() == .call);
    assert(options.bounds.first > 0);
    assert(options.bounds.after < context.tokens.len);
    assert(options.name.end() <= context.source.len);

    const tokens = context.tokens;

    if (tokens[options.bounds.first - 1].is_keyword(.@"try")) return false;
    if (tokens[options.bounds.after].is_keyword(.except)) return false;
    if (!breaks_the_allocator_signature(context, call, options.name)) return false;

    const enclosing = context.pairs.enclosing_at(call.span().offset) orelse return false;

    assert(enclosing.open < tokens.len);

    if (!tokens[enclosing.open].is_punctuation(.paren_open)) return false;

    const callee = context.significant_before(enclosing.open) orelse return false;

    return tokens[callee].kind == .identifier;
}

fn breaks_the_allocator_signature(context: *const Context, call: View, name: Span) bool {
    assert(call.category() == .call);
    assert(name.end() <= context.source.len);

    const leaf = path_names(context, name).leaf;
    const creates = std.mem.eql(u8, leaf, create_method);

    if (!creates) {
        if (!std.mem.eql(u8, leaf, allocation_method)) return false;
    }

    const offset = arguments_open(call) orelse return false;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return false;
    var slots: [argument_slot_count]Bounds = undefined;
    const count = arguments_collect(context, group, &slots);

    if (creates) {
        if (count > 2) return true;
        if (count == 0) return false;

        const target = slots[count - 1];
        return spells_a_value_argument(context, .{ .end = target.after, .start = target.first });
    }

    if (count < 2) return true;
    if (count > 3) return true;

    const target = slots[count - 2];
    return spells_a_value_argument(context, .{ .end = target.after, .start = target.first });
}

fn arguments_collect(
    context: *const Context,
    group: Range,
    slots: *[argument_slot_count]Bounds,
) u32 {
    assert(group.first < group.last);
    assert(group.last < context.tokens.len);

    var count: u32 = 0;
    var start = group.first + 1;

    for (0..argument_scan_max) |_| {
        if (start >= group.last) break;

        const end = context.pairs.argument_end(start, group);
        const lead = significant_within(context, .{ .end = end, .start = start }) orelse break;

        if (count < slots.len) slots[count] = .{ .after = end, .first = lead };

        count += 1;
        start = end + 1;
    }

    assert(count <= argument_scan_max);

    return @min(count, argument_slot_count);
}

fn significant_within(context: *const Context, options: struct { end: u32, start: u32 }) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    for (context.tokens[options.start..options.end], options.start..) |token, index| {
        if (!Token.is_significant(token.kind)) continue;

        const found: u32 = @intCast(index);

        assert(found < options.end);

        return found;
    }

    return null;
}

fn spells_a_value_argument(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const first = significant_within(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    const token = context.tokens[first];
    const text = context.text(token);

    if (spells_a_value_literal(context, first)) return true;
    if (token.is_punctuation(.ampersand)) return true;
    if (token.is_punctuation(.bang)) return true;
    if (std.mem.eql(u8, text, "-")) return true;
    if (std.mem.eql(u8, text, "~")) return true;
    if (std.mem.startsWith(u8, text, "@")) return !zig_rule.builtin_yields_a_type(context, first);
    if (token.is_punctuation(.star)) return false;
    if (token.is_punctuation(.bracket_open)) return false;
    if (std.mem.eql(u8, text, "?")) return false;
    if (token.is_keyword(.@"struct")) return false;
    if (scan.word_listed(&zig_type_openers, text)) return false;
    if (token.kind != .identifier) return false;

    const last = significant_before_within(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    if (first == last) {
        if (support.is_primitive_type(context, text)) return false;
        if (std.ascii.isUpper(text[0])) return false;
        return !declares_a_zig_type(context, token);
    }

    return path_spells_a_value(context, .{ .first = first, .limit = last + 1 });
}

fn declares_a_zig_type(context: *const Context, token: Token) bool {
    assert(token.kind == .identifier);
    assert(token.end() <= context.source.len);

    const bound = binding_of_token(context, token) orelse return false;
    const typed = zig_binding_type_text(context, bound) orelse return false;
    return std.mem.eql(u8, scan.trim_ascii(typed), type_word);
}

fn path_spells_a_value(
    context: *const Context,
    options: struct { first: u32, limit: u32 },
) bool {
    assert(options.first < options.limit);
    assert(options.limit <= context.tokens.len);

    const tokens = context.tokens;
    var depth: u32 = 0;
    var ident_last: ?Token = null;

    for (tokens[options.first..options.limit]) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (token.is_punctuation(.paren_open)) {
            depth += 1;

            continue;
        }

        if (token.is_punctuation(.paren_close)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.dot)) continue;

        if (token.kind == .identifier) {
            ident_last = token;

            continue;
        }

        return true;
    }

    const leaf = ident_last orelse return true;
    const text = context.text(leaf);
    if (text.len == 0) return true;
    return !std.ascii.isUpper(text[0]);
}

fn spells_a_value_literal(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    if (token.kind == .number) return true;
    if (token.kind == .string) return true;
    if (scan.word_in(&value_words, text)) return true;
    return std.mem.startsWith(u8, text, ".");
}

fn resolves_past_out_of_memory(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const span = call.span();
    const source = edge_source_of(context, call) orelse return false;
    const edges = context.tables.edges_of(&context.tables.functions()[source]);
    const start = std.sort.partitionPoint(CallsEdge, edges, span.offset, edge_opens_before);
    var found = false;

    assert(start <= edges.len);

    for (edges[start..]) |edge| {
        if (edge.call.offset != span.offset) break;
        if (edge.call.length != span.length) continue;
        if (returns_out_of_memory(context, edge.target)) return false;

        found = true;
    }

    return found;
}

fn edge_source_of(context: *const Context, call: View) ?u32 {
    assert(call.category() == .call);

    var current: ?View = call;

    for (0..ancestor_depth_max) |_| {
        const held = current orelse return null;
        if (row_of(context, held.index())) |row| return row;

        current = held.boundary_above();
    }

    return null;
}

fn edge_opens_before(offset: u32, edge: CallsEdge) bool {
    assert(edge.call.length > 0);

    return edge.call.offset < offset;
}

fn returns_out_of_memory(context: *const Context, row: u32) bool {
    const functions = context.tables.functions();

    assert(row < functions.len);

    const function = context.view(functions[row].node).as_function() orelse return true;
    const returns = function.returns_span() orelse return true;
    const tokens = context.tokens_in(returns);

    assert(returns.end() <= context.source.len);

    const bang = for (tokens, 0..) |token, index| {
        if (token.is_punctuation(.bang)) break index;
    } else return false;

    if (bang == 0) return true;
    return !error_set_excludes_oom(context, tokens[0..bang]);
}

fn holds_no_error_union(context: *const Context, call: View, options: Bounds) bool {
    const tokens = context.tokens;

    assert(call.category() == .call);
    assert(options.first > 0);
    assert(options.after < tokens.len);

    if (tokens[options.first - 1].is_keyword(.@"try")) return false;
    if (tokens[options.after].is_keyword(.except)) return false;
    if (uses_a_member(context, options.after)) return true;
    if (tests_a_condition(context, options)) return true;
    if (declares_without_error_union(context, call)) return true;
    if (returns_without_error_union(context, call, options)) return true;

    return binds_a_member_use(context, options);
}

fn declares_without_error_union(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    const parent = call.parent() orelse return false;
    const declaration = parent.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;
    if (value.index() != call.index()) return false;

    const typed = declaration.type_of() orelse return false;
    return zig_type_excludes_oom(context, typed.span());
}

fn returns_without_error_union(context: *const Context, call: View, options: Bounds) bool {
    assert(call.category() == .call);
    assert(options.first > 0);

    const previous = context.significant_before(options.first) orelse return false;
    if (!context.tokens[previous].is_keyword(.@"return")) return false;

    const function = context.function_at(call.span().offset) orelse return false;
    const held = function.as_function() orelse return false;
    const returns = held.returns_span() orelse return false;

    return zig_type_excludes_oom(context, returns);
}

fn zig_type_excludes_oom(context: *const Context, span: Span) bool {
    assert(span.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(span);
    if (tokens.len == 0) return false;

    const leading = context.text(tokens[0]);
    if (std.mem.startsWith(u8, leading, "@")) return false;

    if (tokens.len == 1) {
        if (std.mem.eql(u8, leading, "anytype")) return false;
    }

    const bang = for (tokens, 0..) |token, index| {
        if (token.is_punctuation(.bang)) break index;
    } else return !zig_alias_contains_error_union(context, tokens);

    if (bang == 0) return false;
    return error_set_excludes_oom(context, tokens[0..bang]);
}

fn zig_alias_contains_error_union(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= context.tokens.len);

    if (tokens.len != 1) return false;
    if (tokens[0].kind != .identifier) return false;

    const bound = binding_of_token(context, tokens[0]) orelse return false;
    const value = binding_value_of(context, bound) orelse return false;

    return std.mem.findScalar(u8, context.span_text(value.span()), '!') != null;
}

fn uses_a_member(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    if (token.is_punctuation(.bracket_open)) return true;
    if (std.mem.eql(u8, text, orelse_word)) return true;
    if (!std.mem.startsWith(u8, text, ".")) return false;

    return !std.mem.startsWith(u8, text, range_operator);
}

fn tests_a_condition(context: *const Context, options: Bounds) bool {
    const tokens = context.tokens;

    assert(options.first > 0);
    assert(options.after < tokens.len);

    if (compares_with_null(context, options)) return true;

    const index_previous = context.significant_before(options.first) orelse return false;
    const index_after = context.significant_from(tokens[options.after].offset) orelse return false;
    const before = tokens[index_previous];
    const after = tokens[index_after];

    if (before.is_punctuation(.bang)) return true;
    if (scan.word_in(&logic_words, context.text(before))) return true;
    if (scan.word_in(&logic_words, context.text(after))) return true;
    if (!before.is_punctuation(.paren_open)) return false;
    if (!after.is_punctuation(.paren_close)) return false;

    const keyword = context.significant_before(index_previous) orelse return false;
    if (!scan.word_in(&condition_words, context.text(tokens[keyword]))) return false;

    const next = context.significant_after(index_after) orelse return true;
    if (!std.mem.eql(u8, context.text(tokens[next]), capture_marker)) return true;

    return !branch_has_error_capture(context, keyword);
}

fn compares_with_null(context: *const Context, options: Bounds) bool {
    const tokens = context.tokens;

    assert(options.first > 0);
    assert(options.after < tokens.len);

    if (context.significant_from(tokens[options.after].offset)) |after| {
        const operator = tokens[after];

        if (is_equality_punctuation(operator)) {
            if (context.significant_after(after)) |rhs| {
                if (std.mem.eql(u8, context.text(tokens[rhs]), null_word)) return true;
            }
        }
    }

    const before = context.significant_before(options.first) orelse return false;
    const operator = tokens[before];
    if (!is_equality_punctuation(operator)) return false;

    const lhs = context.significant_before(before) orelse return false;
    return std.mem.eql(u8, context.text(tokens[lhs]), null_word);
}

fn is_equality_punctuation(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.is_punctuation(.equal)) return true;
    return token.is_punctuation(.not_equal);
}

fn branch_has_error_capture(context: *const Context, keyword_index: u32) bool {
    assert(keyword_index < context.tokens.len);
    assert(context.tokens[keyword_index].end() <= context.source.len);

    const token = context.tokens[keyword_index];
    const category: View.Category = if (token.is_keyword(.loop)) .loop else .branch;
    const view = context.view_at(category, token.offset) orelse return true;
    var positions = view.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (!std.mem.eql(u8, context.front_text(position), else_word)) continue;

        const else_token = context.front_token(position);
        const else_index = context.lexer_index_at(else_token.offset) orelse return true;
        const after = context.significant_after(else_index) orelse return false;
        return std.mem.eql(u8, context.text(context.tokens[after]), capture_marker);
    }

    return false;
}

fn binds_a_member_use(context: *const Context, options: Bounds) bool {
    const tokens = context.tokens;

    assert(options.first > 0);
    assert(options.after < tokens.len);

    if (!tokens[options.after].is_punctuation(.semicolon)) return false;

    const equals = context.significant_before(options.first) orelse return false;
    const named = context.significant_before(equals) orelse return false;
    const keyword = context.significant_before(named) orelse return false;

    if (!std.mem.eql(u8, context.text(tokens[equals]), "=")) return false;
    if (tokens[named].kind != .identifier) return false;
    if (!scan.word_in(&binding_words, context.text(tokens[keyword]))) return false;

    return used_as_a_member(context, &.{
        .name = context.text(tokens[named]),
        .start = options.after + 1,
    });
}

fn used_as_a_member(
    context: *const Context,
    options: *const struct { name: []const u8, start: u32 },
) bool {
    assert(options.name.len > 0);
    assert(options.start <= context.tokens.len);

    const tokens = context.tokens;
    const stop: u32 = @intCast(@min(tokens.len, options.start + binding_scan_max));
    var depth: u32 = 0;

    for (tokens[options.start..stop], options.start..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.kind == .block_start) depth += 1;

        if (token.kind == .block_end) {
            if (depth == 0) return false;

            depth -= 1;
        }

        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), options.name)) continue;

        const previous = context.significant_before(index) orelse continue;

        if (tokens[previous].is_punctuation(.dot)) continue;
        if (tokens[previous].is_keyword(.@"try")) return false;
        if (index + 1 >= tokens.len) return false;
        if (tokens[index + 1].is_keyword(.except)) return false;
        if (uses_a_member(context, index + 1)) return true;

        if (index > 0) {
            if (tests_a_condition(context, .{ .after = index + 1, .first = index })) return true;
        }
    }

    return false;
}

fn takes_an_io_handle(context: *const Context, call: View, name: Span) bool {
    assert(call.span().end() <= context.source.len);
    assert(call.category() == .call);
    assert(name.end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const leaf = path_names(context, name).leaf;
    if (!scan.word_listed(context.conventions.allocation_methods, leaf)) return false;

    if (call.as_call()) |held| {
        if (held.receiver()) |receiver| {
            if (zig_rule.receives_from_an_io_queue(context, receiver.span())) return true;
        }
    }

    const offset = arguments_open(call) orelse return false;
    const group = context.pairs.arguments_of(context.lexer_index_from(offset)) orelse return false;

    assert(group.first < group.last);

    if (group.first + 1 == group.last) return false;

    const end = context.pairs.argument_end(group.first + 1, group);

    const last = significant_before_within(context, .{
        .end = end,
        .start = group.first + 1,
    }) orelse return false;

    if (std.mem.eql(u8, context.text(context.tokens[last]), io_handle_name)) return true;
    if (calls_an_io_method(context, last)) return true;

    const first = significant_within(context, .{
        .end = end,
        .start = group.first + 1,
    }) orelse return false;

    return zig_rule.is_an_io_handle(
        context,
        token_span(context.tokens, .{ .first = first, .last = last }),
    );
}

fn calls_an_io_method(context: *const Context, last: u32) bool {
    assert(last < context.tokens.len);
    assert(context.front.language == .zig);

    if (!context.tokens[last].is_punctuation(.paren_close)) return false;

    const open = context.significant_before(last) orelse return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const method = context.significant_before(open) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[method]), io_handle_name);
}

fn switches_on_named_errors(context: *const Context, after: u32) bool {
    const tokens = context.tokens;

    assert(after < tokens.len);

    if (!tokens[after].is_keyword(.except)) return false;

    var cursor = after + 1;

    if (cursor + 2 < tokens.len) {
        if (std.mem.eql(u8, context.text(tokens[cursor]), capture_marker)) cursor += 3;
    }

    if (cursor + 1 >= tokens.len) return false;
    if (!tokens[cursor].is_keyword(.match)) return false;
    if (!tokens[cursor + 1].is_punctuation(.paren_open)) return false;

    const subject = context.pairs.partner_of(cursor + 1) orelse return false;
    if (subject + 1 >= tokens.len) return false;

    const open = subject + 1;
    if (tokens[open].kind != .block_start) return false;

    const close = context.pairs.partner_of(open) orelse return false;

    assert(close > open);

    return names_every_error(context, .{ .close = close, .open = open });
}

fn names_every_error(context: *const Context, options: struct { close: u32, open: u32 }) bool {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    for (tokens[options.open + 1 .. options.close], options.open + 1..) |token, index| {
        if (std.mem.eql(u8, context.text(token), out_of_memory_name)) return false;
        if (!token.is_keyword(.branch_else)) continue;
        if (index + 1 >= options.close) return false;
        if (std.mem.eql(u8, context.text(tokens[index + 1]), prong_arrow)) return false;
    }

    return true;
}

fn propagates_named_errors(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    const function = context.function_at(offset) orelse return false;
    const held = function.as_function() orelse return false;
    const returns = held.returns_span() orelse return false;
    const tokens = context.tokens_in(returns);

    assert(returns.end() <= context.source.len);

    const bang = for (tokens, 0..) |token, index| {
        if (token.is_punctuation(.bang)) break index;
    } else return false;

    if (bang == 0) return false;
    return error_set_excludes_oom(context, tokens[0..bang]);
}

fn error_set_excludes_oom(context: *const Context, initial: []const Token) bool {
    assert(initial.len <= context.tokens.len);

    var pending: [error_operand_count_max][]const Token = undefined;
    var count: u32 = 1;

    pending[0] = initial;

    for (0..error_set_step_max) |_| {
        assert(count <= error_operand_count_max);

        if (count == 0) return true;

        count -= 1;

        const operand = error_operand_ungrouped(context, pending[count]);
        if (operand.len == 0) return false;

        if (error_merge_split(context, operand)) |split| {
            if (count + 2 > error_operand_count_max) return false;

            pending[count] = operand[0..split];
            pending[count + 1] = operand[split + 1 ..];
            count += 2;

            continue;
        }

        if (std.mem.eql(u8, context.text(operand[0]), error_word)) {
            if (!error_literal_excludes_oom(context, operand)) return false;

            continue;
        }

        pending[count] = error_alias_value(context, operand) orelse return false;
        count += 1;
    }

    return false;
}

fn error_operand_ungrouped(context: *const Context, operand: []const Token) []const Token {
    assert(operand.len <= context.tokens.len);

    var tokens = operand;

    for (0..error_group_depth_max) |_| {
        if (tokens.len < 2) break;
        if (!tokens[0].is_punctuation(.paren_open)) break;

        const open = context.lexer_index_at(tokens[0].offset) orelse break;
        const close = context.pairs.partner_of(open) orelse break;
        if (context.tokens[close].offset != tokens[tokens.len - 1].offset) break;

        assert(context.tokens[close].is_punctuation(.paren_close));

        tokens = tokens[1 .. tokens.len - 1];
    }

    assert(tokens.len <= operand.len);

    return tokens;
}

fn error_merge_split(context: *const Context, operand: []const Token) ?u32 {
    assert(operand.len > 0);
    assert(operand.len <= context.tokens.len);

    var depth: u32 = 0;

    for (operand, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!std.mem.eql(u8, context.text(token), merge_operator)) continue;

        assert(index < operand.len);

        return @intCast(index);
    }

    return null;
}

fn error_literal_excludes_oom(context: *const Context, operand: []const Token) bool {
    assert(operand.len > 0);
    assert(std.mem.eql(u8, context.text(operand[0]), error_word));

    if (operand.len < 3) return false;
    if (!operand[1].opens_a_group_or_block()) return false;
    if (!std.mem.eql(u8, context.text(operand[operand.len - 1]), "}")) return false;

    for (operand[2 .. operand.len - 1]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.comma)) continue;
        if (token.kind != .identifier) return false;
        if (std.mem.eql(u8, context.text(token), out_of_memory_name)) return false;
    }

    return true;
}

fn error_alias_value(context: *const Context, operand: []const Token) ?[]const Token {
    assert(operand.len > 0);

    if (operand.len != 1) return null;
    if (operand[0].kind != .identifier) return null;

    const node = context.declaration_of(operand[0].offset) orelse return null;
    const declaration = node.as_declaration() orelse return null;
    const value = declaration.value() orelse return null;

    assert(value.span().end() <= context.source.len);

    return context.tokens_in(value.span());
}

fn macros_scan(
    context: *const Context,
    sink: *Sink,
    phases: *const Phases,
    scope: *TestScope,
) void {
    if (!context.conventions.macros_invoke_with_bang) return;

    assert(context.conventions.macros_invoke_with_bang);

    for (context.tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (index + 1 >= context.tokens.len) continue;
        if (!context.tokens[index + 1].is_punctuation(.bang)) continue;

        const name = context.text(token);

        assert(name.len == token.length);

        if (!scan.word_listed(context.conventions.allocation_functions, name)) continue;
        if (passes_nothing(context, @intCast(index + 1))) continue;
        if (!watched_offset(context, phases, token.offset)) continue;
        if (scope.covers(context, token.offset)) continue;

        sink.report_formatted(token.span(), allocates_format, .{
            scan.utf8_or(&.{ .bytes = name, .fallback = "the call" }),
        });
    }
}

fn passes_nothing(context: *const Context, bang: u32) bool {
    assert(bang < context.tokens.len);
    assert(context.tokens[bang].is_punctuation(.bang));

    const open = bang + 1;
    if (open >= context.tokens.len) return false;
    if (!context.tokens[open].opens_a_group_or_block()) return false;

    const close = context.pairs.partner_of(open) orelse return false;

    assert(close > open);

    return close == open + 1;
}

fn literals_scan(
    context: *const Context,
    sink: *Sink,
    phases: *const Phases,
    raises: *const FailureSpans,
    scope: *TestScope,
) void {
    const conventions = context.conventions;

    if (!conventions.collections_allocate) {
        if (conventions.brace_literal_markers.len == 0) {
            if (context.front.language != .go) return;
        }
    }

    if (context.front.language == .python) {
        return python_literals_scan(context, sink, phases, raises, scope);
    }

    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse break;

        assert(function.category() == .function);

        const held = function.as_function() orelse continue;
        const block = held.body() orelse continue;

        assert(block.index() > function.index());

        literals_report(
            context,
            sink,
            .{ .block = block, .function = function, .phases = phases, .raises = raises },
            scope,
        );
    }

    var lambdas = context.views(.lambda);

    for (0..lambdas.remaining) |_| {
        const lambda = lambdas.next() orelse break;

        assert(lambda.category() == .lambda);

        if (lambda.ancestor_of(.function) != null) continue;
        if (lambda.ancestor_of(.lambda) != null) continue;

        const held = lambda.as_function() orelse continue;
        const block = held.body() orelse continue;

        assert(block.index() > lambda.index());

        literals_report(
            context,
            sink,
            .{ .block = block, .function = lambda, .phases = phases, .raises = raises },
            scope,
        );
    }
}

fn python_literals_scan(
    context: *const Context,
    sink: *Sink,
    phases: *const Phases,
    raises: *const FailureSpans,
    scope: *TestScope,
) void {
    assert(context.front.language == .python);
    assert(context.conventions.collections_allocate);

    for (context.tokens, 0..) |token, index| {
        if (!opens_a_collection(context, @intCast(index))) continue;
        if (!watched_offset(context, phases, token.offset)) continue;
        if (scope.covers(context, token.offset)) continue;
        if (raises.contains(token.offset)) continue;

        sink.report(token.span(), collection_message);
    }
}

fn literals_report(
    context: *const Context,
    sink: *Sink,
    options: struct {
        block: View,
        function: View,
        phases: *const Phases,
        raises: *const FailureSpans,
    },
    scope: *TestScope,
) void {
    assert(options.block.span().end() <= context.source.len);
    assert(options.function.as_function() != null);

    const body = options.block.span();
    const first = token_start(context, body.offset);
    const last = token_start(context, body.end());
    const row = row_of(context, options.function.index());

    assert(first <= last);
    assert(body.end() <= context.source.len);

    for (context.tokens[first..last], first..) |token, index| {
        if (!opens_a_collection(context, @intCast(index))) continue;

        const watched = literal_watched(context, token.offset, &.{
            .function = options.function,
            .phases = options.phases,
            .row = row,
        });

        if (!watched) continue;
        if (nests_a_function(context, token.offset, body)) continue;
        if (scope.covers(context, token.offset)) continue;
        if (options.raises.contains(token.offset)) continue;

        sink.report(token.span(), collection_message);
    }
}

fn literal_watched(
    context: *const Context,
    offset: u32,
    options: *const struct { function: View, phases: *const Phases, row: ?u32 },
) bool {
    assert(offset < context.source.len);
    assert(options.function.as_function() != null);

    const innermost = context.function_at(offset) orelse return false;
    if (declaration_of(innermost).index() != options.function.index()) return true;

    const row = options.row orelse return true;

    return row_watches(context, options.phases, .{ .offset = offset, .row = row });
}

fn nests_a_function(context: *const Context, offset: u32, body: Span) bool {
    assert(offset >= body.offset);
    assert(offset < body.end());

    const function = context.front.enclosing(.function, offset) orelse return false;
    const span = function.span();
    if (span.offset < body.offset) return false;
    return span.end() <= body.end();
}

fn opens_a_collection(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language == .go) return go_literals.allocates(context, index);

    const token = context.tokens[index];
    const conventions = context.conventions;

    if (token.is_punctuation(.bracket_open)) {
        if (!conventions.collections_allocate) return false;
        if (python_non_allocating_bracket(context, index)) return false;

        if (opens_a_bracket_literal(context, index)) {
            if (binds_a_pattern(context, index)) return false;
            return !python_folds_constant_collection(context, index);
        }

        return copies_a_slice(context, index);
    }

    if (token.kind != .block_start) return false;
    if (conventions.brace_literal_markers.len == 0) return false;

    assert(token.kind == .block_start);

    return opens_a_brace_literal(context, index);
}

fn python_non_allocating_bracket(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_punctuation(.bracket_open));

    if (context.front.language != .python) return false;

    const offset = context.tokens[index].offset;
    const held = context.view_at(.expression, offset) orelse return false;
    if (held != .python) return false;

    switch (held.python.kind()) {
        .match_as, .match_class, .match_mapping, .match_or, .match_sequence => return true,
        else => {},
    }

    if (python_list_at_offset(held.python, offset)) |list| {
        if (python_list_is_target(list)) return true;
    }

    if (naming.python_node_in_annotation(held.python)) return true;

    const declaration = held.ancestor_of(.declaration) orelse return false;
    if (declaration != .python) return false;
    return declaration.python.kind() == .type_alias;
}

fn python_list_at_offset(start: PythonView, offset: u32) ?PythonView {
    assert(start.index() < start.node_count());
    assert(start.span().offset == offset);

    var current = start;

    for (0..python_target_depth_max) |_| {
        if (current.kind() == .list) return current;

        const child = current.child_first() orelse return null;
        if (child.span().offset != offset) return null;

        current = child;
    }

    return null;
}

fn python_list_is_target(node: PythonView) bool {
    assert(node.kind() == .list);
    assert(node.index() < node.node_count());

    var current = node;

    for (0..python_target_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .list, .parenthesized, .starred, .tuple => {
                current = parent;

                continue;
            },
            .async_for, .comprehension, .@"for" => {
                const target = parent.child_first() orelse return false;
                return target.index() == current.index();
            },
            .assign => {
                const assign = parent.as_assign() orelse return false;
                var targets = assign.targets();

                for (0..targets.remaining) |_| {
                    const target = targets.next() orelse break;
                    if (target.index() == current.index()) return true;
                }

                return false;
            },
            .with_item => {
                const target = parent.child_at(1) orelse return false;
                return target.index() == current.index();
            },
            .delete => return true,
            else => return false,
        }
    }

    return false;
}

fn python_folds_constant_collection(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_punctuation(.bracket_open));

    if (context.front.language != .python) return false;

    const close = context.pairs.partner_of(index) orelse return false;
    const group = python_group_around(context, .{ .close = close, .open = index });
    const before = context.significant_before(group.open) orelse return false;
    if (!std.mem.eql(u8, context.text(context.tokens[before]), in_word)) return false;

    if (context.significant_after(group.close)) |after| {
        const next = context.tokens[after];
        if (next.is_punctuation(.dot)) return false;
        if (next.is_punctuation(.bracket_open)) return false;
        if (next.is_punctuation(.star)) return false;
        if (next.is_punctuation(.other)) return false;
    }

    const is_set = context.tokens[index].exact_kind(PythonKind) == .brace_open;

    return python_elements_are_constant(context, is_set, .{ .close = close, .start = index + 1 });
}

fn python_group_around(context: *const Context, initial: PythonGroup) PythonGroup {
    assert(initial.open < initial.close);
    assert(initial.close < context.tokens.len);

    var group = initial;

    for (0..python_target_depth_max) |_| {
        const before = context.significant_before(group.open) orelse break;
        const after = context.significant_after(group.close) orelse break;
        if (!context.tokens[before].is_punctuation(.paren_open)) break;
        if (context.pairs.partner_of(before) != after) break;

        group = .{ .close = after, .open = before };
    }

    assert(group.open <= initial.open);

    return group;
}

fn python_elements_are_constant(
    context: *const Context,
    is_set: bool,
    options: struct { close: u32, start: u32 },
) bool {
    assert(options.start <= options.close);
    assert(options.close < context.tokens.len);

    const tokens = context.tokens;
    var has_element = false;
    var index = options.start;

    for (0..options.close - options.start) |_| {
        if (index >= options.close) break;

        const token = tokens[index];

        index += 1;

        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.comma)) continue;
        if (token.is_punctuation(.paren_open)) continue;
        if (token.is_punctuation(.paren_close)) continue;
        if (token.is_punctuation(.colon)) return false;

        if (token.kind == .number) {
            has_element = true;

            continue;
        }

        if (token.kind == .string) {
            index = python_string_element_end(context, .{
                .close = options.close,
                .position = index - 1,
            }) orelse return false;

            has_element = true;

            continue;
        }

        if (token.is_punctuation(.other)) {
            if (!is_unary_sign(context.text(token))) return false;

            const next = significant_within(context, .{
                .end = options.close,
                .start = index,
            }) orelse return false;

            if (tokens[next].kind != .number) return false;

            continue;
        }

        if (scan.word_listed(&python_constant_words, context.text(token))) {
            has_element = true;

            continue;
        }

        return false;
    }

    if (is_set) return has_element;
    return true;
}

fn is_unary_sign(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "+")) return true;
    return std.mem.eql(u8, text, "-");
}

fn python_string_element_end(
    context: *const Context,
    options: struct { close: u32, position: u32 },
) ?u32 {
    assert(options.position < options.close);
    assert(options.close < context.tokens.len);

    if (builds_a_string(context, options.position)) return null;

    const token = context.tokens[options.position];

    if (token.exact_kind(PythonKind) == .f_string_start) {
        return python_f_string_end_after(context, .{
            .limit = options.close,
            .start = options.position,
        });
    }

    return options.position + 1;
}

fn python_f_string_end_after(
    context: *const Context,
    options: struct { limit: u32, start: u32 },
) ?u32 {
    assert(options.start < options.limit);
    assert(options.limit <= context.tokens.len);

    const start = options.start + 1;
    var depth: u32 = 1;

    for (context.tokens[start..options.limit], start..) |token, position| {
        const kind = token.exact_kind(PythonKind) orelse continue;

        if (kind == .f_string_start) depth += 1;

        if (kind == .f_string_end) {
            depth -= 1;

            if (depth == 0) {
                const after: u32 = @intCast(position + 1);

                assert(after > options.start);
                assert(after <= options.limit);

                return after;
            }
        }
    }

    return null;
}

fn code_token_before(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    for (0..index) |step| {
        const before: u32 = @intCast(index - 1 - step);

        assert(before < index);

        if (context.tokens[before].kind != .comment) return before;
    }

    return null;
}

fn binds_a_pattern(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(tokens[index].is_punctuation(.bracket_open));

    const close = context.pairs.partner_of(index) orelse return false;
    const limit: u32 = @intCast(tokens.len);

    const after = stream.significant_next(tokens, .{ .from = close + 1, .until = limit }) orelse {
        return false;
    };

    assert(after > close);

    return tokens[after].is_punctuation(.assign);
}

fn opens_a_bracket_literal(context: *const Context, index: u32) bool {
    assert(context.tokens[index].is_punctuation(.bracket_open));

    const before = code_token_before(context, index) orelse return true;
    const previous = context.tokens[before];

    assert(previous.kind != .comment);

    return switch (previous.kind) {
        .identifier, .string => false,
        .punctuation => |punctuation| switch (punctuation) {
            .bracket_close, .paren_close => false,
            else => true,
        },
        .block_end, .block_start, .comment, .keyword, .newline, .number => true,
    };
}

fn copies_a_slice(context: *const Context, index: u32) bool {
    if (!context.conventions.slices_copy) return false;
    if (opens_a_bracket_literal(context, index)) return false;

    if (context.front.language == .python) {
        if (context.tokens[index].exact_kind(PythonKind) == .brace_open) return false;
    }

    const close = context.pairs.partner_of(index) orelse return false;

    assert(close > index);
    assert(context.tokens[index].is_punctuation(.bracket_open));

    if (close + 1 < context.tokens.len) {
        if (context.tokens[close + 1].is_punctuation(.assign)) return false;
    }

    if (python_deletes_slice(context, .{ .close = close, .index = index })) return false;

    var depth: u32 = 0;
    var colons: u32 = 0;

    for (context.tokens[index + 1 .. close]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return false;
        if (token.is_punctuation(.colon)) colons += 1;
    }

    if (colons == 0) return false;

    if (colons == 1) {
        if (slices_a_django_queryset(context, index)) return false;
    }

    return true;
}

fn python_deletes_slice(
    context: *const Context,
    options: struct { close: u32, index: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.index < options.close);
    assert(options.close < tokens.len);

    if (context.front.language != .python) return false;

    const end = tokens[options.close].end();
    const offset = tokens[options.index].offset;
    const subscript = context.front.enclosing(.expression, offset) orelse return false;
    var held = subscript.python;

    for (0..ancestor_depth_max) |_| {
        const ends_there = held.span().end() == end;

        const groups_targets = switch (held.kind()) {
            .list, .parenthesized, .tuple => true,
            else => false,
        };

        const leads_to_target = ends_there or groups_targets;
        if (!leads_to_target) return false;

        const above = held.parent() orelse return false;
        if (above.kind() == .delete) return true;
        if (!ends_there) return false;

        held = above;
    }

    return false;
}

fn slices_a_django_queryset(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_punctuation(.bracket_open));

    if (context.front.language != .python) return false;

    const before = context.significant_before(index) orelse return false;
    return is_django_queryset_chain(context, before);
}

fn is_django_queryset_chain(context: *const Context, initial: u32) bool {
    assert(context.front.language == .python);
    assert(initial < context.tokens.len);

    const tokens = context.tokens;
    var cursor = initial;

    for (0..queryset_chain_max) |_| {
        const token = tokens[cursor];

        if (token.is_punctuation(.paren_close)) {
            const open = context.pairs.partner_of(cursor) orelse return false;
            const callee = context.significant_before(open) orelse return false;

            if (python_opens_a_group(tokens[callee])) {
                cursor = context.significant_before(cursor) orelse return false;
                if (cursor <= open) return false;

                continue;
            }

            if (tokens[callee].kind != .identifier) return false;

            const callee_text = context.text(tokens[callee]);
            const dot = context.significant_before(callee);

            if (dot == null) return std.mem.eql(u8, callee_text, get_queryset_word);
            if (!tokens[dot.?].is_punctuation(.dot)) {
                return std.mem.eql(u8, callee_text, get_queryset_word);
            }

            if (scan.word_listed(&django_queryset_methods, callee_text)) return true;
            if (scan.word_in(&django_queryset_endings, callee_text)) return false;

            cursor = context.significant_before(dot.?) orelse return false;

            continue;
        }

        if (token.is_punctuation(.bracket_close)) {
            const open = context.pairs.partner_of(cursor) orelse return false;
            if (!python_brackets_hold_a_slice(context, open)) return false;

            cursor = context.significant_before(open) orelse return false;

            continue;
        }

        if (token.kind != .identifier) return false;

        const dot = context.significant_before(cursor) orelse return false;
        if (!tokens[dot].is_punctuation(.dot)) return false;
        return scan.word_listed(&django_manager_attributes, context.text(token));
    }

    return false;
}

fn python_opens_a_group(before: Token) bool {
    assert(before.length <= std.math.maxInt(u32));

    if (before.kind == .identifier) return false;
    if (before.is_punctuation(.paren_close)) return false;
    return !before.is_punctuation(.bracket_close);
}

fn python_brackets_hold_a_slice(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.bracket_open));

    const close = context.pairs.partner_of(open) orelse return false;
    const depth = context.pairs.depth_of(open);

    for (open + 1..close) |position| {
        const index: u32 = @intCast(position);
        if (!context.tokens[index].is_punctuation(.colon)) continue;
        if (context.pairs.depth_of(index) == depth + 1) return true;
    }

    return false;
}

fn opens_a_brace_literal(context: *const Context, index: u32) bool {
    assert(context.tokens[index].kind == .block_start);

    const tokens = context.tokens;
    var cursor = code_token_before(context, index) orelse return false;
    var start = index;

    for (0..literal_chain_max) |_| {
        if (tokens[cursor].kind == .identifier) {
            start = literal_type_start(context, cursor);
        } else if (tokens[cursor].is_punctuation(.bracket_close)) {
            start = context.pairs.partner_of(cursor) orelse return false;

            if (start > 0) {
                if (std.mem.eql(u8, context.text(tokens[start - 1]), map_word)) start -= 1;
            }
        } else if (tokens[cursor].is_punctuation(.star)) {
            start = cursor;
        } else {
            break;
        }

        if (start == 0) return false;

        cursor = start - 1;
    }

    if (start < index) {
        if (tokens[cursor].is_punctuation(.ampersand)) {
            start = cursor;

            if (start == 0) return false;

            cursor = start - 1;
        }
    }

    assert(cursor < start);
    assert(start <= index);

    if (!opens_an_expression(context, cursor)) return false;

    const text = context.source[tokens[start].offset..tokens[index].offset];

    for (context.conventions.brace_literal_markers) |marker| {
        if (std.mem.startsWith(u8, text, marker)) return true;
    }

    return false;
}

fn literal_type_start(context: *const Context, index: u32) u32 {
    assert(context.tokens[index].kind == .identifier);

    const tokens = context.tokens;
    var cursor = index;

    for (0..literal_chain_max) |_| {
        if (cursor < 2) break;
        if (!tokens[cursor - 1].is_punctuation(.dot)) break;
        if (tokens[cursor - 2].kind != .identifier) break;

        cursor -= 2;
    }

    assert(cursor <= index);

    return cursor;
}

fn opens_an_expression(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    if (token.is_keyword(.@"return")) return text.len > 0;
    if (std.mem.eql(u8, text, context.conventions.iteration_word)) return text.len > 0;
    if (token.is_punctuation(.colon)) return labels_a_value(context, index);

    const opens = switch (token.kind) {
        .punctuation => |punctuation| switch (punctuation) {
            .assign, .assign_declare, .bracket_open, .comma, .paren_open => true,
            else => false,
        },
        .block_end, .block_start, .comment, .identifier, .keyword, .newline, .number => false,
        .string => false,
    };

    if (opens) assert(token.kind == .punctuation);

    return opens;
}

fn labels_a_value(context: *const Context, colon: u32) bool {
    assert(context.tokens[colon].is_punctuation(.colon));

    if (colon == 0) return false;

    const tokens = context.tokens;
    const label = tokens[colon - 1];

    switch (label.kind) {
        .identifier, .number, .string => {},
        else => return false,
    }

    if (scan.word_in(&label_words, context.text(label))) return false;
    if (colon == 1) return true;

    const held = tokens[colon - 2];

    assert(held.offset <= label.offset);

    if (scan.word_in(&label_words, context.text(held))) return false;
    if (label.kind != .identifier) return true;
    if (held.is_keyword(.declare)) return false;
    if (held.is_keyword(.constant)) return false;
    return !held.is_keyword(.mutable);
}

fn strings_scan(
    context: *const Context,
    sink: *Sink,
    phases: *const Phases,
    raises: *const FailureSpans,
    scope: *TestScope,
) void {
    const conventions = context.conventions;

    if (conventions.strings_build_prefixes.len == 0) {
        if (!conventions.strings_concatenate_allocate) return;
    }

    const quotes = support.quotes_of(context.front.language);
    var constant: ?u32 = null;
    var depth: u32 = 0;

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        const nested = depth > 0;

        if (quotes) |held| depth = support.quote_depth(held, depth, token);
        if (nested) continue;

        if (constant_through(context, index, constant)) |last| {
            constant = last;

            continue;
        }

        const built = builds_a_string(context, index) or
            concatenates_a_string(context, index) or
            formats_a_string_percent(context, index) or
            language_rule.repeats_a_string(context, index);
        if (!built) continue;
        if (!watched_offset(context, phases, token.offset)) continue;
        if (scope.covers(context, token.offset)) continue;
        if (raises.contains(token.offset)) continue;

        assert(token.kind != .comment);
        assert(token.length > 0);

        sink.report(
            support.literal_span(context, index),
            "the expression builds a string; format into a fixed buffer reserved during " ++
                "initialization",
        );
    }
}

fn builds_a_string(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind != .string) return false;

    if (spells_a_format_string(context, index)) return true;

    const text = context.text(token);

    assert(text.len == token.length);

    for (context.conventions.strings_build_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return true;
    }

    return false;
}

fn spells_a_format_string(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.kind == .string);
    assert(token.length > 0);

    if (context.front.language != .python) return false;

    const kind = token.exact_kind(PythonKind) orelse return false;
    if (kind == .string_format) return true;
    if (kind != .f_string_start) return false;

    const prefix = context.text(token);
    if (std.mem.findAny(u8, prefix, "tT") != null) return true;

    var depth: u32 = 1;

    for (context.tokens[index + 1 ..]) |piece| {
        const piece_kind = piece.exact_kind(PythonKind) orelse continue;
        if (piece_kind == .brace_open) return true;
        if (piece_kind == .f_string_start) depth += 1;

        if (piece_kind == .f_string_end) {
            depth -= 1;

            if (depth == 0) return false;
        }
    }

    return false;
}

fn formats_a_string_percent(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return false;

    const token = context.tokens[index];
    if (!token.is_punctuation(.other)) return false;
    if (!std.mem.eql(u8, context.text(token), "%")) return false;

    const before = operand_before(context, index) orelse return false;
    if (operand_after(context, index) == null) return false;
    return spells_a_string_operand(context, context.tokens[before]);
}

fn concatenates_a_string(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.conventions.strings_concatenate_allocate) return false;

    const token = context.tokens[index];
    if (!token.is_punctuation(.other)) return false;

    const operator = context.text(token);
    if (!std.mem.startsWith(u8, operator, "+")) return false;

    const before = operand_before(context, index) orelse return false;
    if (!context.tokens[before].ends_a_value()) return false;

    assert(before < index);

    if (operand_after(context, index)) |after| {
        if (spells_a_string_operand(context, context.tokens[after])) return true;
    }

    if (!std.mem.eql(u8, operator, "+")) return false;
    return spells_a_string_operand(context, context.tokens[before]);
}

fn constant_through(context: *const Context, index: u32, constant: ?u32) ?u32 {
    assert(index < context.tokens.len);
    assert((constant orelse 0) < context.tokens.len);

    if (!context.conventions.strings_concatenate_allocate) return null;

    const token = context.tokens[index];
    if (!token.is_punctuation(.other)) return null;
    if (!std.mem.eql(u8, context.text(token), "+")) return null;

    const before = operand_before(context, index) orelse return null;
    const after = operand_after(context, index) orelse return null;
    if (!spells_a_constant_string(context, before)) return null;
    if (!spells_a_constant_string(context, after)) return null;

    const last = adjacent_string(context, after, .after);

    if (operand_after(context, last)) |next| {
        if (extends_an_operand(context, next)) return null;
    }

    assert(before < index);
    assert(last > index);

    if (constant) |end| {
        if (end == before) return last;
    }

    const first = adjacent_string(context, before, .before);
    const leading = operand_before(context, first) orelse return last;
    if (takes_an_operand(context, leading)) return null;
    return last;
}

fn adjacent_string(context: *const Context, index: u32, side: Side) u32 {
    assert(index < context.tokens.len);
    assert(spells_a_constant_string(context, index));

    var held = index;

    for (0..literal_run_max) |_| {
        const reached = switch (side) {
            .after => operand_after(context, held),
            .before => operand_before(context, held),
        };

        const next = reached orelse break;
        if (!spells_a_constant_string(context, next)) break;

        held = next;
    }

    assert(spells_a_constant_string(context, held));

    return held;
}

fn extends_an_operand(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind == .string) return true;
    if (token.is_punctuation(.bracket_open)) return true;
    if (token.is_punctuation(.dot)) return true;
    if (token.is_punctuation(.paren_open)) return true;
    if (token.is_punctuation(.star)) return true;
    return std.mem.eql(u8, context.text(token), "%");
}

fn takes_an_operand(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind == .string) return true;
    if (token.is_punctuation(.star)) return true;
    return scan.word_in(&operand_operators, context.text(token));
}

fn spells_a_constant_string(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!spells_a_string_operand(context, token)) return false;
    if (builds_a_string(context, index)) return false;

    const quotes = support.quotes_of(context.front.language) orelse return true;
    return !quotes.opens(token) and !quotes.closes(token);
}

fn operand_before(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..operand_scan_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        if (context.tokens[cursor].kind != .comment) break;
    } else return null;

    assert(cursor < index);

    return cursor;
}

fn operand_after(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    var cursor = index + 1;

    for (0..operand_scan_max) |_| {
        if (cursor >= context.tokens.len) return null;
        if (context.tokens[cursor].kind != .comment) break;

        cursor += 1;
    } else return null;

    assert(cursor > index);
    assert(cursor < context.tokens.len);

    return cursor;
}

fn spells_a_string_operand(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .string) return false;
    if (spells_a_character(context, token)) return false;

    const text = context.text(token);

    assert(text.len == token.length);

    for (context.conventions.strings_bytes_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return false;
    }

    return true;
}

fn spells_a_character(context: *const Context, token: Token) bool {
    assert(token.kind == .string);
    assert(token.length > 0);

    return switch (context.front.language) {
        .go => token.exact_kind(GoKind) == .rune_literal,
        .rust => token.exact_kind(RustKind) == .char_literal,
        else => false,
    };
}

pub fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

pub fn expect_count_at(
    comptime path: []const u8,
    language: Language,
    options: *const struct { expected: u32, source: []const u8 },
) !void {
    comptime assert(path.len > 0);
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.expected <= testing.limits.diagnostic_count_max);

    const subject = @This();

    const AtPath = struct {
        pub const rule = subject.rule;

        pub fn run(context: *const Context, sink: *Sink) void {
            var scoped = context.*;

            scoped.path = path;

            subject.run(&scoped, sink);
        }
    };

    var findings = try testing.analyze(AtPath, language, options.source);
    defer findings.deinit();

    if (findings.count() != options.expected) findings.print();

    try std.testing.expectEqual(options.expected, findings.count());
}

fn expect_inlining_keeps_findings(
    language: Language,
    pair: *const struct { distinct: bool = false, helper: []const u8, inlined: []const u8 },
    expected: []const []const u8,
) !void {
    assert(languages.linted_set.contains(language));
    assert(pair.helper.len > 0);
    assert(pair.inlined.len > 0);
    assert(expected.len > 0);

    var helper_lines: [inlining_line_count_max][]const u8 = undefined;
    var inlined_lines: [inlining_line_count_max][]const u8 = undefined;
    var expected_lines: [inlining_line_count_max][]const u8 = undefined;
    const helper_found = try finding_lines(language, pair.helper, &helper_lines);
    const inlined_found = try finding_lines(language, pair.inlined, &inlined_lines);

    try std.testing.expect(expected.len <= expected_lines.len);

    @memcpy(expected_lines[0..expected.len], expected);
    std.mem.sort([]const u8, expected_lines[0..expected.len], {}, line_less);

    const helper_kept = if (pair.distinct) lines_distinct(helper_found) else helper_found;
    const inlined_kept = if (pair.distinct) lines_distinct(inlined_found) else inlined_found;

    try std.testing.expectEqualDeep(inlined_kept, helper_kept);
    try std.testing.expectEqualDeep(expected_lines[0..expected.len], inlined_kept);
}

fn finding_lines(
    language: Language,
    source: []const u8,
    lines: *[inlining_line_count_max][]const u8,
) ![][]const u8 {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    const count = findings.count();

    try std.testing.expect(count <= lines.len);

    for (lines[0..count], 0..) |*line, index| {
        line.* = line_around(source, findings.span(@intCast(index)).offset);
    }

    std.mem.sort([]const u8, lines[0..count], {}, line_less);

    return lines[0..count];
}

fn line_around(source: []const u8, offset: u32) []const u8 {
    assert(offset < source.len);

    const newline = std.mem.findScalarLast(u8, source[0..offset], '\n');
    const start = if (newline) |position| position + 1 else 0;
    const end = std.mem.findScalarPos(u8, source, offset, '\n') orelse source.len;

    assert(start <= offset);
    assert(offset <= end);

    return std.mem.trim(u8, source[start..end], " ");
}

fn line_less(_: void, left: []const u8, right: []const u8) bool {
    assert(left.len > 0);
    assert(right.len > 0);

    return std.mem.lessThan(u8, left, right);
}

fn lines_distinct(lines: [][]const u8) [][]const u8 {
    var kept: u32 = 0;

    assert(lines.len <= inlining_line_count_max);

    for (lines) |line| {
        if (kept > 0) {
            if (std.mem.eql(u8, lines[kept - 1], line)) continue;
        }

        lines[kept] = line;
        kept += 1;
    }

    assert(kept <= lines.len);

    return lines[0..kept];
}

test "a heap constructor is reported" {
    const source = "fn work() {\n    let values = Vec::with_capacity(4);\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "Vec::with_capacity") != null);
}

test "an empty collection constructor is quiet and the call that grows it is reported" {
    const empty = "fn work() -> Vec<u8> {\n    let map: HashMap<u8, u8> = HashMap::new();\n" ++
        "    let text = String::new();\n    let values: Vec<u8> = vec![];\n    Vec::default()\n}\n";

    const grown = "fn work() {\n    let mut text = String::new();\n    text.push_str(\"a\");\n" ++
        "    let mut values = vec![];\n    values.push(1);\n}\n";

    const sized = "fn work() {\n    let values = vec![0; 4];\n" ++
        "    let text = String::with_capacity(4);\n}\n";

    try testing.expect_quiet(@This(), .rust, empty);
    try testing.expect_anchors(@This(), .rust, grown, &.{ .{ 3, 5 }, .{ 5, 5 } });
    try expect_count(.rust, sized, 2);
}

test "a read into a buffer and an entry insertion are reported" {
    const source = "fn work(file: &mut File, counts: &mut Counts, block: &mut [u8]) {\n" ++
        "    let mut text = String::new();\n    file.read_to_string(&mut text);\n" ++
        "    counts.entry(1).or_insert(0);\n    file.read_exact(block);\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 3, 5 }, .{ 4, 5 } });
}

test "a turbofish or a qualified path still names the constructor" {
    const turbofish = "fn work() {\n    let values = Vec::<u8>::with_capacity(4);\n}\n";
    const qualified = "fn work() {\n    let held = std::rc::Rc::new(4);\n}\n";
    const collected = "fn work(items: &[u8]) {\n    let v = items.iter().collect::<Vec<_>>();\n}\n";

    try expect_count(.rust, turbofish, 1);
    try expect_count(.rust, qualified, 1);
    try expect_count(.rust, collected, 1);
}

test "a clone of a range is quiet" {
    const source = "fn work(source: &[u8], range: Range<usize>, held: &Range<usize>) {\n" ++
        "    let raw = &source[range.clone()];\n    read(range.clone());\n" ++
        "    read(held.clone());\n    let root = 0..source.len();\n" ++
        "    read(root.clone());\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a clone of a shared pointer counts a reference" {
    const source = "struct Worker {\n    handle: Arc<Handle>,\n" ++
        "    pub root: std::rc::Rc<Node>,\n    len: u8,\n}\n\n" ++
        "fn work(worker: &Worker, shared: &Arc<Pool>) {\n" ++
        "    read(worker.handle.clone());\n    read(worker\n        .root\n        .clone());\n" ++
        "    read(worker.len.clone());\n    read(shared.clone());\n}\n";

    const owned = "struct Worker {\n    name: String,\n}\n\n" ++
        "fn work(worker: &Worker) {\n    read(worker.name.clone());\n}\n";

    const mixed = "struct Worker {\n    handle: Arc<Handle>,\n}\n\n" ++
        "struct Pool {\n    handle: Handle,\n}\n\n" ++
        "fn work(worker: &Worker) {\n    read(worker.handle.clone());\n}\n";

    const elsewhere = "fn work(worker: &Worker) {\n    read(worker.handle.clone());\n}\n";

    const reached = "struct Worker {\n    handle: Arc<Handle>,\n}\n\n" ++
        "fn work(worker: &Worker) {\n    read(worker.handle.name().clone());\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, owned, 1);
    try expect_count(.rust, mixed, 1);
    try expect_count(.rust, elsewhere, 1);
    try expect_count(.rust, reached, 1);
}

test "a conversion of a number allocates nothing" {
    const source = "struct Size {\n    len: u8,\n}\n\nfn work(size: &Size, count: u32) {\n" ++
        "    read(size.len.into());\n    read(count.into());\n}\n";

    const text = "fn work(letter: char, name: &str, held: impl Into<String>) {\n" ++
        "    read(letter.into());\n    read(name.into());\n    read(held.into());\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, text, 3);
}

test "a clone of a heap value is reported" {
    const source = "fn work(text: String, items: &Vec<u8>) {\n    read(text.clone());\n" ++
        "    read(items.clone());\n    let Some(found) = lookup() else {\n" ++
        "        return;\n    };\n    read(found.clone());\n}\n";

    try expect_count(.rust, source, 3);
}

test "a byte string after a plus is not a concatenation" {
    const source = "fn work(directory: &[u8]) -> usize {\n" ++
        "    directory.len() + b\"_rels/\".len()\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a growth method and a string concatenation are reported" {
    const source = "fn work(mut v: Vec<u8>, s: String) -> String {\n    v.push(1);\n" ++
        "    v.clone();\n    s + \"tail\"\n}\n";

    try expect_count(.rust, source, 3);
}

test "an allocation inside a zig test is quiet" {
    const source = "test \"work\" {\n    const values = try gpa.alloc(u8, 4);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig growth method is reported" {
    const source = "fn work(list: *List) !void {\n    try list.append(1);\n" ++
        "    try map.put(1, 2);\n}\n";

    try expect_count(.zig, source, 2);
}

test "a zig growth call that cannot fail does not allocate" {
    const bare = "fn work(set: *Set, list: *List) void {\n    set.insert(1);\n\n" ++
        "    if (set.full()) list.insert(2);\n}\n";

    const named = "fn work(table: *Table) void {\n" ++
        "    table.insert(1, 2) catch |err| switch (err) {\n" ++
        "        error.Duplicate => unreachable,\n        error.Full => {},\n    };\n}\n\n" ++
        "fn more(table: *Table) error{Full}!void {\n    try table.insert(1, 2);\n}\n";

    const exhausted = "fn grow(list: *List, gpa: Allocator) void {\n" ++
        "    list.append(gpa, 1) catch |err| switch (err) {\n" ++
        "        error.OutOfMemory => unreachable,\n    };\n}\n";

    try testing.expect_quiet(@This(), .zig, bare);
    try testing.expect_quiet(@This(), .zig, named);
    try expect_count(.zig, exhausted, 1);
}

test "a zig growth call in a braceless capture body cannot fail" {
    const quiet = "fn pad(rendered: *Rendered, count: u32) void {\n" ++
        "    for (0..count) |_| rendered.append('_');\n" ++
        "    for (names, 0..) |name, index| rendered.insert(index, name);\n}\n";

    const tried = "fn pad(rendered: *Rendered, gpa: Allocator, count: u32) !void {\n" ++
        "    for (0..count) |_| try rendered.append(gpa, '_');\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, tried, 1);
}

test "a zig create through an io handle names a file, not an allocation" {
    const direct = "fn make(io: Io, path: Path) !bool {\n" ++
        "    return try files.create(io, path);\n}\n";

    const member = "fn make(lint: *Lint, path: Path) !bool {\n" ++
        "    return try files.create(lint.io, path);\n}\n";

    const single = "fn make(gpa: Allocator) !*Node {\n    return try gpa.create(Node);\n}\n";

    const trailing = "fn make(gpa: Allocator) !*Node {\n    return try gpa.create(\n" ++
        "        Node,\n    );\n}\n";

    const arena = "fn make(t: *T, name: Name) !Node {\n" ++
        "    return try Tag.identifier.create(t.arena, name);\n}\n";

    try testing.expect_quiet(@This(), .zig, direct);
    try testing.expect_quiet(@This(), .zig, member);
    try expect_count(.zig, single, 1);
    try expect_count(.zig, trailing, 1);
    try expect_count(.zig, arena, 1);
}

test "a zig growth call standing alone after a comment cannot fail" {
    const commented = "fn mark(set: *Set) void {\n    // Mark the theme.\n" ++
        "    set.insert(.theme);\n}\n";

    const tried = "fn mark(set: *Set) !void {\n    // Mark the theme.\n" ++
        "    try set.insert(.theme);\n}\n";

    try testing.expect_quiet(@This(), .zig, commented);
    try expect_count(.zig, tried, 1);
}

test "a zig helper or type only tests reach is test code" {
    const helper = "fn lexed(gpa: Allocator) !List {\n    var found: List = .empty;\n\n" ++
        "    try found.append(gpa, 1);\n\n    return found;\n}\n\n" ++
        "test \"lexes\" {\n    _ = try lexed(std.testing.allocator);\n}\n";

    const shared = "pub fn run(gpa: Allocator) !void {\n    _ = try lexed(gpa);\n}\n\n" ++
        helper;

    const recorder = "const Recorder = struct {\n    sources: List,\n\n" ++
        "    fn apply(recorder: *Recorder, gpa: Allocator) !void {\n" ++
        "        try recorder.sources.append(gpa, 1);\n    }\n};\n\n" ++
        "fn loaded(recorder: *Recorder) !void {\n    try load(Recorder, recorder);\n}\n\n" ++
        "test \"records\" {\n    var recorder: Recorder = .{ .sources = .empty };\n\n" ++
        "    try loaded(&recorder);\n}\n";

    try testing.expect_quiet(@This(), .zig, helper);
    try expect_count(.zig, shared, 1);
    try testing.expect_quiet(@This(), .zig, recorder);
}

test "an allocation during initialization is quiet" {
    const source = "fn init() {\n    let values = Vec::with_capacity(4);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an odin procedure declared as main or called only from it is initialization" {
    const source = "package p\n\nhelper :: proc() -> int {\n\tlist: [dynamic]int\n" ++
        "\tappend(&list, 1)\n\treturn len(list)\n}\n\nmain :: proc() {\n" ++
        "\tbuilder := strings.builder_make()\n\tcount := helper()\n\t_ = count\n" ++
        "\t_ = builder\n\twork()\n}\n\nwork :: proc() {\n\tlist: [dynamic]int\n" ++
        "\tappend(&list, 1)\n}\n\nserve :: proc() {\n\twork()\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 19, 2 }});
}

test "a function called only from initialization is initialization" {
    const source = "fn main() {\n    load_pool();\n}\n\nfn load_pool() {\n" ++
        "    let v = vec![1, 2];\n}\n";

    const shared = "fn main() {\n    load_pool();\n    work();\n}\n\nfn work() {\n" ++
        "    load_pool();\n}\n\nfn load_pool() {\n    let v = vec![1, 2];\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, shared, 1);
}

test "a function main calls outside its loops is initialization whatever its name" {
    const head = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "const Usage = enum { general, secondary };\n\n" ++
        "fn EnvironmentType(comptime usage: Usage) type {\n    return struct {\n" ++
        "        const Environment = @This();\n\n        values: []u64,\n\n" ++
        "        pub fn run(gpa: Allocator, count: usize) !void {\n" ++
        "            var environment: Environment = undefined;\n" ++
        "            environment.values = try gpa.alloc(u64, count);\n" ++
        "            defer gpa.free(environment.values);\n\n            _ = usage;\n" ++
        "        }\n    };\n}\n\npub fn ";

    const tail = "(gpa: Allocator, seed: u64) !void {\n" ++
        "    const operations = try generate(gpa, 16);\n" ++
        "    defer gpa.free(operations);\n\n" ++
        "    const usage: Usage = if (seed % 2 == 0) .general else .secondary;\n\n" ++
        "    switch (usage) {\n        inline else => |held| {\n" ++
        "            try EnvironmentType(held).run(gpa, operations.len);\n        },\n" ++
        "    }\n}\n\nfn generate(gpa: Allocator, count: usize) ![]u64 {\n" ++
        "    return try gpa.alloc(u64, count);\n}\n";

    const entry = head ++ "main" ++ tail;
    const renamed = head ++ "start" ++ tail;

    try testing.expect_quiet(@This(), .zig, entry);
    try testing.expect_anchors(@This(), .zig, renamed, &.{ .{ 13, 38 }, .{ 35, 16 } });
}

test "a function main calls inside its loop is not initialization" {
    const source = "struct Response {\n    msg: String,\n}\n\nfn main() {\n" ++
        "    let names = load();\n    loop {\n" ++
        "        let response = handle_request(&names);\n" ++
        "        let response = response.serialize();\n        send(response);\n" ++
        "    }\n}\n\nfn load() -> Vec<u8> {\n    vec![1, 2]\n}\n\n" ++
        "fn handle_request(names: &[u8]) -> Response {\n" ++
        "    assert!(!names.is_empty());\n    Response { msg: String::new() }\n}\n\n" ++
        "fn send(text: String) {\n    drop(text);\n}\n\nimpl Response {\n" ++
        "    fn serialize(&self) -> String {\n" ++
        "        format!(\"error: {}\", self.msg)\n    }\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 29, 9 }});
}

test "a python main is initialization only before its last loop and outside its loops" {
    const source = "def parse(argument):\n    return [argument]\n\n\ndef load():\n" ++
        "    return [1, 2]\n\n\ndef work(item):\n    return f\"item {item}\"\n\n\n" ++
        "def report(results):\n    return \", \".join(results)\n\n\ndef main(arguments):\n" ++
        "    for argument in arguments:\n        parse(argument)\n    table = load()\n" ++
        "    results = []\n    for item in table:\n        results.append(work(item))\n" ++
        "    print(report(results))\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 14, 12 },
        .{ 23, 9 },
        .{ 2, 12 },
        .{ 10, 12 },
    });
}

test "a zig main allocates after initialization in its loops and from its last loop on" {
    const source = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n\n" ++
        "pub fn main(gpa: Allocator, arguments: []const []const u8, rounds: u32) !void {\n" ++
        "    for (arguments) |argument| {\n        try check(gpa, argument);\n    }\n\n" ++
        "    var list: std.ArrayList(u64) = .empty;\n    defer list.deinit(gpa);\n\n" ++
        "    try list.ensureTotalCapacity(gpa, 16);\n\n" ++
        "    const table = try table_build(gpa);\n    defer gpa.free(table);\n\n" ++
        "    for (0..rounds) |_| {\n        try step(gpa, table);\n" ++
        "        try list.append(gpa, table[0]);\n    }\n\n" ++
        "    try summary(gpa, list.items);\n}\n\n" ++
        "fn check(gpa: Allocator, argument: []const u8) !void {\n" ++
        "    const copy = try gpa.dupe(u8, argument);\n    defer gpa.free(copy);\n}\n\n" ++
        "fn table_build(gpa: Allocator) ![]u64 {\n    return try gpa.alloc(u64, 64);\n}\n\n" ++
        "fn step(gpa: Allocator, table: []u64) !void {\n" ++
        "    const scratch = try gpa.alloc(u64, table.len);\n    defer gpa.free(scratch);\n" ++
        "}\n\nfn summary(gpa: Allocator, items: []const u64) !void {\n" ++
        "    const copy = try gpa.dupe(u64, items);\n    defer gpa.free(copy);\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 19, 13 },
        .{ 26, 22 },
        .{ 35, 25 },
        .{ 40, 22 },
    });
}

test "a call inside a closure does not make its callee initialization" {
    const rust = "fn direct() -> Vec<u8> {\n    vec![1]\n}\n\n" ++
        "fn helper(index: u8) -> Vec<u8> {\n    vec![index]\n}\n\n" ++
        "pub fn new() -> Vec<Vec<u8>> {\n    let first = direct();\n" ++
        "    let mut all = vec![first];\n" ++
        "    all.extend((0..2).map(|index| helper(index)));\n    all\n}\n";

    const python = "def helper(value):\n    return [value]\n\n\ndef direct(values):\n" ++
        "    return [values]\n\n\ndef setup(values):\n" ++
        "    ordered = sorted(values, key=lambda value: helper(value))\n" ++
        "    return direct(ordered)\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 6, 5 }});
    try testing.expect_anchors(@This(), .python, python, &.{.{ 2, 12 }});
}

test "moving zig code from main into a helper keeps every finding" {
    const table_helper = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\nfn build(gpa: Allocator, names: []const []const u8) ![][]u8 {\n" ++
        "    const table = try gpa.alloc([]u8, names.len);\n" ++
        "    for (names, table) |name, *slot| {\n        slot.* = try gpa.dupe(u8, name);\n" ++
        "    }\n    return table;\n}\n\n" ++
        "pub fn main(gpa: Allocator, names: []const []const u8) !void {\n" ++
        "    const table = try build(gpa, names);\n    for (table) |entry| {\n" ++
        "        const copy = try gpa.dupe(u8, entry);\n        gpa.free(copy);\n    }\n}\n";

    const table_inlined = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\npub fn main(gpa: Allocator, names: []const []const u8) !void {\n" ++
        "    const table = try gpa.alloc([]u8, names.len);\n" ++
        "    for (names, table) |name, *slot| {\n        slot.* = try gpa.dupe(u8, name);\n" ++
        "    }\n    for (table) |entry| {\n        const copy = try gpa.dupe(u8, entry);\n" ++
        "        gpa.free(copy);\n    }\n}\n";

    const load_helper = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n\n" ++
        "fn load(gpa: Allocator) ![]u8 {\n    const buffer = try gpa.alloc(u8, 64);\n" ++
        "    return buffer;\n}\n\npub fn main(gpa: Allocator, rounds: u32) !void {\n" ++
        "    const buffer = try load(gpa);\n    for (0..rounds) |_| {\n" ++
        "        const copy = try gpa.dupe(u8, buffer);\n        gpa.free(copy);\n    }\n}\n";

    const load_inlined = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\npub fn main(gpa: Allocator, rounds: u32) !void {\n" ++
        "    const buffer = try gpa.alloc(u8, 64);\n    for (0..rounds) |_| {\n" ++
        "        const copy = try gpa.dupe(u8, buffer);\n        gpa.free(copy);\n    }\n}\n";

    try expect_inlining_keeps_findings(.zig, &.{
        .helper = table_helper,
        .inlined = table_inlined,
    }, &.{
        "const copy = try gpa.dupe(u8, entry);",
        "slot.* = try gpa.dupe(u8, name);",
    });

    try expect_inlining_keeps_findings(.zig, &.{
        .helper = load_helper,
        .inlined = load_inlined,
    }, &.{
        "const copy = try gpa.dupe(u8, buffer);",
    });
}

test "moving zig code into a helper that runs the last loop keeps every finding" {
    const drain_helper = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\npub fn main(gpa: Allocator, names: []const []const u8) !void {\n" ++
        "    for (names) |name| {\n        const copy = try gpa.dupe(u8, name);\n" ++
        "        gpa.free(copy);\n    }\n    try drain(gpa, names);\n}\n\n" ++
        "fn drain(gpa: Allocator, names: []const []const u8) !void {\n" ++
        "    const queue = try gpa.alloc(u8, names.len);\n    for (names) |name| {\n" ++
        "        const entry = try gpa.dupe(u8, name);\n        gpa.free(entry);\n    }\n" ++
        "    const summary = try gpa.dupe(u8, queue);\n    gpa.free(summary);\n}\n";

    const drain_inlined = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\npub fn main(gpa: Allocator, names: []const []const u8) !void {\n" ++
        "    for (names) |name| {\n        const copy = try gpa.dupe(u8, name);\n" ++
        "        gpa.free(copy);\n    }\n    const queue = try gpa.alloc(u8, names.len);\n" ++
        "    for (names) |name| {\n        const entry = try gpa.dupe(u8, name);\n" ++
        "        gpa.free(entry);\n    }\n    const summary = try gpa.dupe(u8, queue);\n" ++
        "    gpa.free(summary);\n}\n";

    const serve_helper = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\nfn serve(gpa: Allocator, requests: []const []const u8) !void {\n" ++
        "    const pending = try gpa.alloc(u8, requests.len);\n    for (requests) |request| {\n" ++
        "        const copy = try gpa.dupe(u8, request);\n        gpa.free(copy);\n    }\n" ++
        "    const report = try gpa.dupe(u8, pending);\n    gpa.free(report);\n}\n\n" ++
        "pub fn main(gpa: Allocator, requests: []const []const u8) !void {\n" ++
        "    const config = try gpa.alloc(u8, 16);\n    try serve(gpa, requests);\n" ++
        "    const closing = try gpa.dupe(u8, config);\n    gpa.free(closing);\n}\n";

    const serve_inlined = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n" ++
        "\npub fn main(gpa: Allocator, requests: []const []const u8) !void {\n" ++
        "    const config = try gpa.alloc(u8, 16);\n" ++
        "    const pending = try gpa.alloc(u8, requests.len);\n    for (requests) |request| {\n" ++
        "        const copy = try gpa.dupe(u8, request);\n        gpa.free(copy);\n    }\n" ++
        "    const report = try gpa.dupe(u8, pending);\n    gpa.free(report);\n" ++
        "    const closing = try gpa.dupe(u8, config);\n    gpa.free(closing);\n}\n";

    try expect_inlining_keeps_findings(.zig, &.{
        .helper = drain_helper,
        .inlined = drain_inlined,
    }, &.{
        "const copy = try gpa.dupe(u8, name);",
        "const entry = try gpa.dupe(u8, name);",
        "const summary = try gpa.dupe(u8, queue);",
    });

    try expect_inlining_keeps_findings(.zig, &.{
        .helper = serve_helper,
        .inlined = serve_inlined,
    }, &.{
        "const closing = try gpa.dupe(u8, config);",
        "const copy = try gpa.dupe(u8, request);",
        "const report = try gpa.dupe(u8, pending);",
    });
}

test "moving python code from main into a helper keeps every finding" {
    const table_helper = "def build(names):\n    table = {}\n    for name in names:\n" ++
        "        table[name] = [name]\n    return table\n\n\ndef main(names):\n" ++
        "    table = build(names)\n    for name in names:\n        print([table[name]])\n";

    const table_inlined = "def main(names):\n    table = {}\n    for name in names:\n" ++
        "        table[name] = [name]\n    for name in names:\n        print([table[name]])\n";

    const load_helper = "def load(names):\n    table = [names]\n    return table\n\n\n" ++
        "def main(names):\n    table = load(names)\n    for name in table:\n" ++
        "        print([name])\n";

    const load_inlined = "def main(names):\n    table = [names]\n    for name in table:\n" ++
        "        print([name])\n";

    try expect_inlining_keeps_findings(.python, &.{
        .helper = table_helper,
        .inlined = table_inlined,
    }, &.{
        "print([table[name]])",
        "table[name] = [name]",
    });

    try expect_inlining_keeps_findings(.python, &.{
        .helper = load_helper,
        .inlined = load_inlined,
    }, &.{
        "print([name])",
    });
}

test "moving python code into a helper that runs the last loop keeps every finding" {
    const drain_helper = "def main(names):\n    for name in names:\n        print([name])\n" ++
        "    drain(names)\n\n\ndef drain(names):\n    queue = []\n    for name in names:\n" ++
        "        queue.append(name)\n    summary = \", \".join(queue)\n    return summary\n";

    const drain_inlined = "def main(names):\n    for name in names:\n        print([name])\n" ++
        "    queue = []\n    for name in names:\n        queue.append(name)\n" ++
        "    summary = \", \".join(queue)\n    return summary\n";

    const serve_helper = "def serve(requests):\n    pending = []\n    for request in requests:\n" ++
        "        pending.append(request)\n    summary = [pending]\n    return summary\n\n\n" ++
        "def main(requests):\n    config = [requests]\n    serve(config)\n    print([config])\n";

    const serve_inlined = "def main(requests):\n    config = [requests]\n    pending = []\n" ++
        "    for request in config:\n        pending.append(request)\n    summary = [pending]\n" ++
        "    print([config])\n";

    try expect_inlining_keeps_findings(.python, &.{
        .helper = drain_helper,
        .inlined = drain_inlined,
    }, &.{
        "print([name])",
        "queue.append(name)",
        "summary = \", \".join(queue)",
    });

    try expect_inlining_keeps_findings(.python, &.{
        .helper = serve_helper,
        .inlined = serve_inlined,
    }, &.{
        "pending.append(request)",
        "print([config])",
        "summary = [pending]",
    });
}

test "moving rust code from main into a helper keeps every finding" {
    const table_helper = "fn build(names: &[String]) -> Vec<String> {\n" ++
        "    let mut table = Vec::with_capacity(names.len());\n    for name in names {\n" ++
        "        table.push(name.clone());\n    }\n    table\n}\n\nfn main() {\n" ++
        "    let names = vec![String::from(\"a\")];\n    let table = build(&names);\n" ++
        "    for entry in &table {\n        let copy = entry.to_string();\n        drop(copy);\n" ++
        "    }\n}\n";

    const table_inlined = "fn main() {\n    let names = vec![String::from(\"a\")];\n" ++
        "    let mut table = Vec::with_capacity(names.len());\n    for name in &names {\n" ++
        "        table.push(name.clone());\n    }\n    for entry in &table {\n" ++
        "        let copy = entry.to_string();\n        drop(copy);\n    }\n}\n";

    const load_helper = "fn load(size: usize) -> Vec<u8> {\n" ++
        "    let buffer = Vec::with_capacity(size);\n    buffer\n}\n\nfn main() {\n" ++
        "    let buffer = load(64);\n    for byte in &buffer {\n" ++
        "        let copy = byte.to_string();\n        drop(copy);\n    }\n}\n";

    const load_inlined = "fn main() {\n    let buffer: Vec<u8> = Vec::with_capacity(64);\n" ++
        "    for byte in &buffer {\n        let copy = byte.to_string();\n        drop(copy);\n" ++
        "    }\n}\n";

    try expect_inlining_keeps_findings(.rust, &.{
        .helper = table_helper,
        .inlined = table_inlined,
    }, &.{
        "let copy = entry.to_string();",
        "table.push(name.clone());",
        "table.push(name.clone());",
    });

    try expect_inlining_keeps_findings(.rust, &.{
        .helper = load_helper,
        .inlined = load_inlined,
    }, &.{
        "let copy = byte.to_string();",
    });
}

test "moving rust code into a helper that runs the last loop keeps every finding" {
    const drain_helper = "fn main() {\n    let names = vec![String::from(\"a\")];\n" ++
        "    for name in &names {\n        let copy = name.to_string();\n        drop(copy);\n" ++
        "    }\n    drain(&names);\n}\n\nfn drain(names: &[String]) {\n" ++
        "    let mut queue = Vec::with_capacity(names.len());\n    for name in names {\n" ++
        "        queue.push(name.clone());\n    }\n    let summary = queue.join(\", \");\n" ++
        "    drop(summary);\n}\n";

    const drain_inlined = "fn main() {\n    let names = vec![String::from(\"a\")];\n" ++
        "    for name in &names {\n        let copy = name.to_string();\n        drop(copy);\n" ++
        "    }\n    let mut queue = Vec::with_capacity(names.len());\n    for name in &names {\n" ++
        "        queue.push(name.clone());\n    }\n    let summary = queue.join(\", \");\n" ++
        "    drop(summary);\n}\n";

    const serve_helper = "fn serve(requests: &[String]) {\n" ++
        "    let mut pending = Vec::with_capacity(requests.len());\n" ++
        "    for request in requests {\n        pending.push(request.clone());\n    }\n" ++
        "    let report = pending.join(\", \");\n    drop(report);\n}\n\nfn main() {\n" ++
        "    let config = vec![String::from(\"a\")];\n    serve(&config);\n" ++
        "    let closing = config.join(\", \");\n    drop(closing);\n}\n";

    const serve_inlined = "fn main() {\n    let config = vec![String::from(\"a\")];\n" ++
        "    let mut pending = Vec::with_capacity(config.len());\n    for request in &config {\n" ++
        "        pending.push(request.clone());\n    }\n    let report = pending.join(\", \");\n" ++
        "    drop(report);\n    let closing = config.join(\", \");\n    drop(closing);\n}\n";

    try expect_inlining_keeps_findings(.rust, &.{
        .helper = drain_helper,
        .inlined = drain_inlined,
    }, &.{
        "let copy = name.to_string();",
        "let summary = queue.join(\", \");",
        "queue.push(name.clone());",
        "queue.push(name.clone());",
    });

    try expect_inlining_keeps_findings(.rust, &.{
        .helper = serve_helper,
        .inlined = serve_inlined,
    }, &.{
        "let closing = config.join(\", \");",
        "let report = pending.join(\", \");",
        "pending.push(request.clone());",
        "pending.push(request.clone());",
    });
}

test "a python helper is judged at each line by its most run-like call site" {
    const looping_helper = "def fill(names):\n    table = {}\n    for name in names:\n" ++
        "        table[name] = [name]\n    return table\n\n\ndef main(names):\n" ++
        "    first = fill(names)\n    for name in names:\n        print([first[name]])\n" ++
        "        fill(names)\n";

    const looping_inlined = "def main(names):\n    table = {}\n    for name in names:\n" ++
        "        table[name] = [name]\n    first = table\n    for name in names:\n" ++
        "        print([first[name]])\n        table = {}\n        for name in names:\n" ++
        "            table[name] = [name]\n";

    const shared_helper = "def fill(names):\n    table = {}\n    for name in names:\n" ++
        "        table[name] = [name]\n    return table\n\n\ndef main(names):\n" ++
        "    first = fill(names)\n    second = fill(names)\n    for name in names:\n" ++
        "        print([first[name], second[name]])\n";

    const shared_inlined = "def main(names):\n    table = {}\n    for name in names:\n" ++
        "        table[name] = [name]\n    first = table\n    table = {}\n" ++
        "    for name in names:\n        table[name] = [name]\n    second = table\n" ++
        "    for name in names:\n        print([first[name], second[name]])\n";

    try expect_inlining_keeps_findings(.python, &.{
        .distinct = true,
        .helper = looping_helper,
        .inlined = looping_inlined,
    }, &.{
        "print([first[name]])",
        "table = {}",
        "table[name] = [name]",
    });

    try expect_inlining_keeps_findings(.python, &.{
        .distinct = true,
        .helper = shared_helper,
        .inlined = shared_inlined,
    }, &.{
        "print([first[name], second[name]])",
        "table[name] = [name]",
    });
}

test "a rust helper is judged at each line by its most run-like call site" {
    const looping_helper = "fn fill(names: &[String]) -> Vec<String> {\n" ++
        "    let mut table = Vec::with_capacity(names.len());\n    for name in names {\n" ++
        "        table.push(name.clone());\n    }\n    table\n}\n\nfn main() {\n" ++
        "    let names = vec![String::from(\"a\")];\n    let first = fill(&names);\n" ++
        "    for name in &names {\n        let copy = name.to_string();\n        drop(copy);\n" ++
        "        fill(&names);\n    }\n    drop(first);\n}\n";

    const looping_inlined = "fn main() {\n    let names = vec![String::from(\"a\")];\n" ++
        "    let mut table = Vec::with_capacity(names.len());\n    for name in &names {\n" ++
        "        table.push(name.clone());\n    }\n    let first = table;\n" ++
        "    for name in &names {\n        let copy = name.to_string();\n        drop(copy);\n" ++
        "        let mut table = Vec::with_capacity(names.len());\n" ++
        "        for name in &names {\n            table.push(name.clone());\n        }\n    }\n" ++
        "    drop(first);\n}\n";

    try expect_inlining_keeps_findings(.rust, &.{
        .distinct = true,
        .helper = looping_helper,
        .inlined = looping_inlined,
    }, &.{
        "let copy = name.to_string();",
        "let mut table = Vec::with_capacity(names.len());",
        "table.push(name.clone());",
    });
}

test "a call the call table cannot resolve keeps its namesake in the run phase" {
    const rust = "struct AppStatus {\n    value: u32,\n}\n\nimpl AppStatus {\n" ++
        "    fn create_help_text(&self) -> String {\n        format!(\"{}\", self.value)\n" ++
        "    }\n}\n\nfn setup(app_status: &AppStatus) {\n" ++
        "    let text = app_status.create_help_text();\n    drop(text);\n}\n\n" ++
        "fn update_help_text(app_status: Res<AppStatus>, texts: &mut [String]) {\n" ++
        "    for text in texts.iter_mut() {\n        *text = app_status.create_help_text();\n" ++
        "    }\n}\n";

    const python = "class Report:\n    def __init__(self, value):\n        self.value = value\n" ++
        "        self.text = self.describe(value)\n\n    def describe(self, value):\n" ++
        "        return [value]\n\n\ndef update(report, items):\n    for item in items:\n" ++
        "        item.text = report.describe(item.value)\n";

    const inherited = "class Base:\n    def __init__(self, value):\n        self.value = value\n" ++
        "        self.check()\n\n    def check(self):\n        return [self.value]\n\n\n" ++
        "class Child(Base):\n    def refresh(self, items):\n        for item in items:\n" ++
        "            super().check()\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 7, 9 }});
    try testing.expect_anchors(@This(), .python, python, &.{.{ 7, 16 }});
    try testing.expect_anchors(@This(), .python, inherited, &.{.{ 7, 16 }});
}

test "an unresolved call reaches no namesake its shape rules out" {
    const free = "def describe(value):\n    return [value]\n\n\nclass Report:\n" ++
        "    def __init__(self, value):\n        self.text = describe(value)\n\n\n" ++
        "def update(module, items):\n    for item in items:\n" ++
        "        item.text = module.describe(item.value)\n";

    const path = "struct Buffer {\n    bytes: Vec<u8>,\n}\n\nimpl Buffer {\n" ++
        "    fn new() -> Buffer {\n        Buffer::with_capacity(16)\n    }\n\n" ++
        "    fn with_capacity(capacity: usize) -> Buffer {\n" ++
        "        Buffer { bytes: Vec::with_capacity(capacity) }\n    }\n\n" ++
        "    fn grow(&mut self, extra: usize) {\n        for _ in 0..extra {\n" ++
        "            let more: Vec<u8> = Vec::with_capacity(extra);\n            drop(more);\n" ++
        "        }\n    }\n}\n";

    const typed = "struct Compiler {\n    states: Vec<u32>,\n}\n\nimpl Compiler {\n" ++
        "    fn new() -> Compiler {\n" ++
        "        let mut compiler = Compiler { states: Vec::new() };\n" ++
        "        compiler.add_empty();\n        compiler\n    }\n\n" ++
        "    fn add_empty(&mut self) {\n        self.states.push(0);\n    }\n}\n\n" ++
        "fn compile(builder: &mut Builder, count: u32) {\n    for _ in 0..count {\n" ++
        "        builder.add_empty();\n    }\n}\n";

    try testing.expect_quiet(@This(), .python, free);
    try testing.expect_anchors(@This(), .rust, path, &.{.{ 16, 33 }});
    try testing.expect_quiet(@This(), .rust, typed);
}

test "an unresolved call through an untyped receiver reaches no namesake when several fit" {
    const ambiguous = "class Index:\n    def __init__(self, table):\n" ++
        "        self.attach(table)\n\n    def attach(self, table):\n" ++
        "        self.columns = [table]\n\n\nclass Default:\n    def attach(self, table):\n" ++
        "        self.table = table\n\n\ndef copy(items, other):\n    for item in items:\n" ++
        "        item.attach(other)\n";

    try testing.expect_quiet(@This(), .python, ambiguous);
}

test "a super call reaches the namesake its class header names, or else the only one" {
    const inherited = "class Base:\n    def __init__(self, value):\n        self.value = value\n" ++
        "        self.check()\n\n    def check(self):\n        return [self.value]\n\n\n" ++
        "class Other:\n    def __init__(self):\n        self.check()\n\n    def check(self):\n" ++
        "        return [0]\n\n\nclass Child(Base):\n    def refresh(self, items):\n" ++
        "        for item in items:\n            super().check()\n";

    const grandparent = "class Base:\n    def __init__(self, value):\n" ++
        "        self.value = value\n        self.check()\n\n    def check(self):\n" ++
        "        return [self.value]\n\n\nclass Middle(Base):\n    def describe(self):\n" ++
        "        return self.value\n\n\nclass Child(Middle):\n    def refresh(self, items):\n" ++
        "        for item in items:\n            super().check()\n";

    try testing.expect_anchors(@This(), .python, inherited, &.{.{ 7, 16 }});
    try testing.expect_anchors(@This(), .python, grandparent, &.{.{ 7, 16 }});
}

test "an unresolved call reaches only a namesake that can take its arguments" {
    const namesake_helper = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\nfn EnvironmentType(comptime size: u32) type {\n" ++
        "    return struct {\n        const Environment = @This();\n\n" ++
        "        storage: *Storage,\n\n" ++
        "        pub fn run(gpa: Allocator, storage: *Storage, count: u32) !void {\n" ++
        "            var env: Environment = .{ .storage = storage };\n" ++
        "            const buffer = try gpa.alloc(u8, count * size);\n" ++
        "            defer gpa.free(buffer);\n" ++
        "            try env.open_then_apply(gpa, buffer);\n        }\n\n" ++
        "        fn open_then_apply(env: *Environment, gpa: Allocator, buffer: []u8) !void {\n" ++
        "            for (buffer) |*byte| {\n" ++
        "                const copy = try gpa.dupe(u8, buffer);\n" ++
        "                defer gpa.free(copy);\n                byte.* = copy[0];\n" ++
        "                env.tick();\n            }\n        }\n\n" ++
        "        fn tick(env: *Environment) void {\n            for (0..1_000) |_| {\n" ++
        "                env.storage.run();\n            }\n        }\n    };\n}\n\n" ++
        "pub fn main(gpa: Allocator, storage: *Storage) !void {\n" ++
        "    try EnvironmentType(16).run(gpa, storage, 4);\n}\n";

    const namesake_inlined = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\nfn EnvironmentType(comptime size: u32) type {\n" ++
        "    return struct {\n        const Environment = @This();\n\n" ++
        "        storage: *Storage,\n\n" ++
        "        fn open_then_apply(env: *Environment, gpa: Allocator, buffer: []u8) !void {\n" ++
        "            for (buffer) |*byte| {\n" ++
        "                const copy = try gpa.dupe(u8, buffer);\n" ++
        "                defer gpa.free(copy);\n                byte.* = copy[0];\n" ++
        "                env.tick();\n            }\n        }\n\n" ++
        "        fn tick(env: *Environment) void {\n            for (0..1_000) |_| {\n" ++
        "                env.storage.run();\n            }\n        }\n    };\n}\n\n" ++
        "pub fn main(gpa: Allocator, storage: *Storage) !void {\n" ++
        "    var env: EnvironmentType(16) = .{ .storage = storage };\n" ++
        "    const buffer = try gpa.alloc(u8, 4 * 16);\n    defer gpa.free(buffer);\n" ++
        "    try env.open_then_apply(gpa, buffer);\n}\n";

    try expect_inlining_keeps_findings(.zig, &.{
        .helper = namesake_helper,
        .inlined = namesake_inlined,
    }, &.{
        "const copy = try gpa.dupe(u8, buffer);",
    });
}

test "a collection literal in a closure reports like the call beside it" {
    const python = "def setup(values):\n" ++
        "    return sorted(values, key=lambda value: list([value]))\n\n\ndef main(values):\n" ++
        "    ordered = sorted(values, key=lambda value: [value])\n    for value in ordered:\n" ++
        "        print(value)\n";

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 2, 45 }, .{ 2, 50 }, .{ 6, 48 } });
}

test "a join call with no argument is not the allocating join" {
    const rust = "use std::thread;\n\npub fn run(parts: Vec<String>) -> String {\n" ++
        "    let handle = thread::spawn(|| 1);\n    let joined = parts.join(\"/\");\n" ++
        "    handle.join().unwrap();\n    joined\n}\n";

    const python = "def run(parts, worker):\n    joined = \", \".join(parts)\n" ++
        "    worker.join()\n    return joined\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 5, 18 }});
    try testing.expect_anchors(@This(), .python, python, &.{.{ 2, 14 }});
}

test "a zig create or alloc that cannot be the allocator's is quiet" {
    const source = "const Slot = struct {\n    value: u32,\n\n    fn create(value: u32) Slot {\n" ++
        "        return .{ .value = value };\n    }\n};\n\nconst Ring = struct {\n" ++
        "    fn append(ring: *Ring, value: u32) error{Full}!void {\n        _ = ring;\n" ++
        "        _ = value;\n    }\n};\n\n" ++
        "pub fn quiet(bus: anytype, glib: anytype, list: anytype, ring: *Ring, buffer: []u8)" ++
        " !u32 {\n    bus.emit(&Event.create(.{ .tick = 1 }, 0));\n" ++
        "    list.getOrPut(1).value_ptr.* = 2;\n    list.addOne().* = 3;\n" ++
        "    global.alloc().free(buffer);\n    list.configure(global.alloc());\n\n" ++
        "    const slot = glib.ext.create(Slot);\n" ++
        "    const page = list.realloc(buffer, 64) orelse return 0;\n\n" ++
        "    slot.* = Slot.create(page[0]);\n    try ring.append(slot.value);\n\n" ++
        "    if (list.allocator.resize(buffer, 64)) return 1;\n" ++
        "    if (!list.allocator.resize(buffer, 32)) return 2;\n" ++
        "    if (slot.value > 0 and list.allocator.resize(buffer, 16)) return 3;\n" ++
        "    return slot.value;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig allocation that can fail with out of memory still reports" {
    const source = "const Arena = struct {\n    gpa: Allocator,\n\n" ++
        "    fn create(arena: *Arena, comptime T: type) !*T {\n" ++
        "        return arena.gpa.create(T);\n    }\n};\n\n" ++
        "pub fn loud(gpa: Allocator, arena: *Arena, list: anytype) !*Node {\n" ++
        "    const first = try gpa.create(Node);\n" ++
        "    const second = gpa.create(Node) catch return error.Full;\n" ++
        "    const third = gpa.create(Node);\n    const fourth = try arena.create(Node);\n" ++
        "    const buffer = try gpa.alloc(u8, 64);\n\n" ++
        "    if (list.allocator.resize(buffer, 64)) |grown| first.* = grown else |_| {};\n" ++
        "    first.* = second.*;\n    fourth.* = (try third).*;\n\n" ++
        "    return gpa.create(Node);\n}\n\n" ++
        "pub fn wrappers(t: *Translator, client: *Client) !ZigNode {\n" ++
        "    const node = try ZigTag.type.create(t.arena, \"usize\");\n" ++
        "    const tls = Connection.Tls.create(client, node, 443, t.stream) catch return" ++
        " error.Tls;\n\n    t.connection = tls;\n\n" ++
        "    return ZigTag.type.create(t.arena, \"f32\");\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 5, 16 },
        .{ 10, 23 },
        .{ 11, 20 },
        .{ 12, 19 },
        .{ 13, 24 },
        .{ 14, 24 },
        .{ 16, 9 },
        .{ 20, 12 },
        .{ 24, 22 },
        .{ 25, 17 },
        .{ 29, 12 },
    });
}

test "a name that merely opens with an initializer word is watched" {
    const prefixed = "fn init_pool() {\n    let v = vec![1, 2];\n}\n";

    const builder = "fn build_response() -> String {\n    let v = String::from(\"a\");\n" ++
        "    v\n}\n";

    const failing = "fn work() -> Result<(), String> {\n    Err(format!(\"a\"))\n}\n";

    try expect_count(.rust, prefixed, 1);
    try expect_count(.rust, builder, 1);
    try expect_count(.rust, failing, 1);
}

test "an allocating macro is reported" {
    try expect_count(.rust, "fn work() {\n    let values = vec![1, 2];\n}\n", 1);
}

test "a go builtin is reported" {
    const source = "func work() {\n\tvalues := make([]int, 4)\n}\n";
    var findings = try testing.analyze(@This(), .go, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "make") != null);
}

test "a go composite literal is reported where it lives on the heap" {
    const source = "func work() {\n\tvalues := []int{1, 2}\n\tm := map[string]int{}\n" ++
        "\tp := &Point{}\n\tq := Point{}\n\ta := [2]int{1, 2}\n}\n";

    const header = "func work() {\n\tfor _, v := range []int{1} {\n\t\tuse(v)\n\t}\n}\n";

    try expect_count(.go, source, 3);
    try expect_count(.go, header, 1);
}

test "a go string builder is reported" {
    const source = "func work(x int) string {\n\ts := fmt.Sprintf(\"%d\", x)\n" ++
        "\treturn s + \"a\"\n}\n";

    try expect_count(.go, source, 2);
}

test "an odin dynamic literal and an append are reported" {
    const source = "package fixture\n\nwork :: proc() {\n    values := [dynamic]int{}\n" ++
        "    append(&values, 1)\n    p := Point{}\n}\n";

    try expect_count(.odin, source, 2);
}

test "an odin procedure marked as a test allocates freely" {
    const source = "package fixture\n\npool: [dynamic]^int\n\n@(test)\nholds :: proc() {\n" ++
        "    held := new(int)\n    for _ in 0..<4 {\n" ++
        "        free(new(int) if held != nil else held)\n    }\n" ++
        "    run(proc() { append(&pool, new(int)) })\n}\n\n" ++
        "run :: proc(f: proc()) { f() }\n\nserve :: proc() {\n" ++
        "    append(&pool, new(int))\n}\n";

    try expect_count(.odin, source, 2);
}

test "a python destructuring pattern binds names rather than building a list" {
    const python = "def run(argv, value):\n    if argv[1:] in ([\"--help\"],):\n" ++
        "        return [value] in argv\n    [first] = argv\n    return first\n";

    try expect_count(.python, python, 3);
}

test "a python slice copy and a format string are reported" {
    const source = "def work(x):\n    a = x[:]\n    b = x[0]\n    c = f\"a{x}\"\n" ++
        "    d = x.copy()\n    return sorted(x)\n";

    try expect_count(.python, source, 4);
}

test "a python slice an assignment writes into copies nothing" {
    try expect_count(.python, "def fill(results, values):\n    results[1:] = values\n", 0);
    try expect_count(.python, "def head(results):\n    first = results[1:]\n    return first\n", 1);
}

test "a python method called only from the constructor is initialization" {
    const source = "class Pool:\n    def __init__(self):\n        self.load()\n\n" ++
        "    def load(self):\n        self.items = [1, 2]\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a chain anchors past a try expression" {
    const source = "fn f(text: &str) -> Option<String> {\n    Some(\n" ++
        "        text.find(\"a\")\n.map(|found| found + 1)?\n            .to_string(),\n" ++
        "    )\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 3, 9 }});
}

test "a chain anchors past a macro brace group" {
    const source = "fn f() -> String {\n    let value = toml::toml! {\n        a = 1\n" ++
        "    }\n.to_string();\n    value\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 2, 17 }});
}

test "a chain anchors past an indexed literal" {
    const source = "fn f() -> Vec<u8> {\n    b\"ab\"[..].to_owned()\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 2, 5 }});
}

test "a decl literal behind try anchors at the dot" {
    const source = "fn f() void {\n" ++
        "    var list: std.ArrayList(u8) = try .initCapacity(a, 1);\n_ = list;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 39 }});
}

test "a comment ahead of a literal leaves it a literal" {
    const source = "def work():\n    values = (\n        # note\n        [1, 2]\n    )\n";

    try expect_count(.python, source, 1);
}

test "a literal inside a nested function is reported once" {
    const source = "def work():\n    def inner():\n        values = [1, 2]\n    return inner\n";

    try expect_count(.python, source, 1);
}

test "a literal in the second nested function is still reported once" {
    const source = "def work():\n    def first():\n        return 1\n    def second():\n" ++
        "        return [1, 2]\n";

    try expect_count(.python, source, 1);
}

test "a function inside a test block is inside the test" {
    const source = "test \"outer\" {\n    fn work() void {\n" ++
        "        const v = try gpa.alloc(u8, 4);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a bare call is not a method call" {
    try testing.expect_quiet(@This(), .rust, "fn work() {\n    let v = to_vec();\n}\n");
}

test "a reported call span starts at the receiver" {
    const source = "fn work(a: A) {\n    let v = a.b.to_vec();\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    const span = findings.span(0);

    try std.testing.expectEqualStrings("a.b.to_vec()", source[span.offset..span.end()]);
}

test "a function beside a test block is not inside it" {
    const after = "fn work() void {\n    const v = try gpa.alloc(u8, 4);\n}\n\n" ++
        "test \"t\" {\n    const x = 1;\n}\n";

    const before = "test \"t\" {\n    const x = 1;\n}\n\nfn work() void {\n" ++
        "    const v = try gpa.alloc(u8, 4);\n}\n";

    try expect_count(.zig, after, 1);
    try expect_count(.zig, before, 1);
}

test "a literal ahead of a nested function still belongs to the outer one" {
    const python = "def work():\n    values = [1, 2]\n    def inner():\n        return 1\n";

    try expect_count(.python, python, 1);
}

test "a macro belongs to the function whose tokens cover it" {
    const before = "fn work() {\n    let v = vec![1, 2];\n}\n\nfn init() {\n    let a = 1;\n}\n";
    const after = "fn init() {\n    let a = 1;\n}\n\nfn work() {\n    let v = vec![1, 2];\n}\n";

    try expect_count(.rust, before, 1);
    try expect_count(.rust, after, 1);
}

test "an unwrap ends the receiver path" {
    const unwrapped = "fn work(m: *M) !void {\n    try m.log.?.append(1);\n}\n";
    const appended = [_][]const u8{"append allocates; reserve the memory during initialization"};

    try testing.expect_findings(@This(), .zig, unwrapped, &appended);
}

test "a call chain wrapped across lines is named as it is on one line" {
    const wrapped_zig = "const List = struct { items: Items };\n\n" ++
        "fn work(gpa: Allocator, list: *List, value: u8) !void {\n    try list\n" ++
        "        .items\n        .append(gpa, value);\n}\n";

    const single_zig = "const List = struct { items: Items };\n\n" ++
        "fn work(gpa: Allocator, list: *List, value: u8) !void {\n" ++
        "    try list.items.append(gpa, value);\n}\n";

    const wrapped_testing = "fn work() !void {\n    const bytes = try std.testing\n" ++
        "        .allocator.alloc(u8, 4);\n    _ = bytes;\n}\n";

    const appended = [_][]const u8{
        "list.items.append allocates; reserve the memory during initialization",
    };

    try testing.expect_findings(@This(), .zig, wrapped_zig, &appended);
    try testing.expect_findings(@This(), .zig, single_zig, &appended);
    try testing.expect_quiet(@This(), .zig, wrapped_testing);
}

test "a nested format string builds one string" {
    const format = "def work(x):\n    return f'{f\"{x}\"}'\n";

    try expect_count(.python, format, 1);
}

test "local error aliases without OutOfMemory do not imply allocation" {
    const source = "const CapacityError = error{Full};\n" ++
        "const WriteError = CapacityError;\n" ++
        "fn write(table: *Table) WriteError!void {\n    try table.insert(1);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "allocating unresolved and cyclic error aliases remain conservative" {
    const source = "const AllocError = error{OutOfMemory};\n" ++
        "const Cycle = Cycle;\n" ++
        "fn one(list: *List) AllocError!void {\n    try list.append(1);\n}\n" ++
        "fn two(list: *List) Unknown!void {\n    try list.append(1);\n}\n" ++
        "fn three(list: *List) Cycle!void {\n    try list.append(1);\n}\n";

    try expect_count(.zig, source, 3);
}

test "a zig call into the std allocation api is reported" {
    const source = "const mem = std.mem;\nconst path = @import(\"path.zig\");\n\n" ++
        "fn grow(gpa: Allocator, map: *Map, list: *List, deque: *Deque, buffer: []u8) !void {\n" ++
        "    _ = try map.getOrPut(gpa, 1);\n" ++
        "    _ = try map.getOrPutValue(gpa, 1, 2);\n" ++
        "    _ = try map.fetchPut(gpa, 1, 2);\n" ++
        "    try list.insertSlice(gpa, 0, \"a\");\n" ++
        "    try list.resize(gpa, 4);\n" ++
        "    _ = try list.addManyAsSlice(gpa, 4);\n" ++
        "    _ = try list.addManyAsArray(gpa, 4);\n" ++
        "    try list.ensureTotalCapacityPrecise(gpa, 4);\n" ++
        "    _ = try list.clone(gpa);\n" ++
        "    _ = try list.toOwnedSliceSentinel(gpa, 0);\n" ++
        "    _ = try gpa.dupeSentinel(u8, \"a\", 0);\n" ++
        "    _ = try std.fmt." ++ "allocPrintSentinel(gpa, \"{d}\", .{1}, 0);\n" ++
        "    try deque.pushBack(gpa, 1);\n" ++
        "    _ = try mem.join(gpa, \",\", parts);\n" ++
        "    _ = try std.Io.Dir.path.join(gpa, parts);\n" ++
        "    _ = try dir.readFileAlloc(io, name, gpa, limit);\n" ++
        "    _ = try map.getPtr(1);\n" ++
        "    _ = try path.join(buffer, parts);\n" ++
        "}\n";

    const caught = "fn read(dir: Dir, gpa: Allocator) []u8 {\n" ++
        "    return dir.readFileAlloc(io, name, gpa, limit) catch &.{};\n}\n";

    const bookkeeping = "fn find(b: *Bucket, s: *SafeAllocator, ptr: *AllocFooter) void {\n" ++
        "    const entry = fromLargeAlloc(ptr);\n\n" ++
        "    if (b.lastAlloc(s, .zero)) |footer| use(entry, footer);\n}\n";

    try expect_count(.zig, source, 16);
    try expect_count(.zig, caught, 1);
    try testing.expect_quiet(@This(), .zig, bookkeeping);
}

test "a zig merged error set without OutOfMemory cannot run out of memory" {
    const literals = "fn put(q: *Queue) (error{Closed} || error{Canceled})!void {\n" ++
        "    try q.put(1);\n}\n";

    const named = "const QueueClosedError = error{Closed};\n\n" ++
        "const Cancelable = error{\n    /// Caller requested cancellation.\n" ++
        "    Canceled,\n};\n\n" ++
        "fn put(q: *Queue) (QueueClosedError || Cancelable)!usize {\n" ++
        "    try q.put(1);\n\n    return 0;\n}\n";

    const nested = "const Cancelable = error{Canceled};\n\n" ++
        "fn put(q: *Queue) ((error{Closed} || error{Full}) || Cancelable)!void {\n" ++
        "    try q.put(1);\n}\n";

    const allocating = "fn put(q: *Queue) (error{Closed} || Allocator.Error)!void {\n" ++
        "    try q.put(1);\n}\n";

    const exhausted = "fn put(q: *Queue) (error{Closed} || error{OutOfMemory})!void {\n" ++
        "    try q.put(1);\n}\n";

    try testing.expect_quiet(@This(), .zig, literals);
    try testing.expect_quiet(@This(), .zig, named);
    try testing.expect_quiet(@This(), .zig, nested);
    try expect_count(.zig, allocating, 1);
    try expect_count(.zig, exhausted, 1);
}

test "a django tests module and a pytest conftest are test files" {
    const case = "from django.test import TestCase\n\n\n" ++
        "class OrderTests(TestCase):\n    @classmethod\n    def setUpTestData(cls):\n" ++
        "        cls.names = ['a', 'b']\n";

    const fixture = "import pytest\n\n\n@pytest.fixture\ndef order_names():\n" ++
        "    return ['a', 'b']\n";

    const command = "class Command(BaseCommand):\n    def handle(self, *labels):\n" ++
        "        return ['a', 'b']\n";

    try expect_count_at("orders/tests.py", .python, &.{ .expected = 0, .source = case });
    try expect_count_at("conftest.py", .python, &.{ .expected = 0, .source = fixture });
    try expect_count_at("orders/test_orders.py", .python, &.{ .expected = 0, .source = case });
    try expect_count_at("orders/models.py", .python, &.{ .expected = 1, .source = case });
    try expect_count_at("orders/fixtures.py", .python, &.{ .expected = 1, .source = fixture });

    try expect_count_at("django/core/management/commands/test.py", .python, &.{
        .expected = 1,
        .source = command,
    });
}

test "a python format string builds a string whatever its prefix" {
    const source = "def work(name):\n" ++
        "    a = f\"{name}\"\n" ++
        "    b = F'{name}'\n" ++
        "    c = rf\"{name}\"\n" ++
        "    d = fR'{name}'\n" ++
        "    e = Rf\"{name}\"\n" ++
        "    g = FR\"{name}\"\n" ++
        "    h = t\"{name}\"\n" ++
        "    i = Tr'{name}'\n" ++
        "    j = rb\"x\"\n" ++
        "    k = r\"x\"\n" ++
        "    return a, b, c, d, e, g, h, i, j, k\n";

    try expect_count(.python, source, 8);
}

test "a concatenation reads a string literal on either side of the plus" {
    const python = "def work(name):\n    a = name + 'x'\n    b = 'x' + name\n" ++
        "    name += 'x'\n    c = name + \"x\"\n    return a, b, c\n";

    const rust = "fn code(c: u32) -> u32 {\n    c + 'a' as u32\n}\n";
    const go = "func shift(r rune) rune {\n\treturn r + 'a'\n}\n";

    try expect_count(.python, python, 4);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .go, go);
}

test "a concatenation of string literals alone is a constant" {
    const go = "package p\n\nfunc usage(label string) (string, string) {\n" ++
        "\treturn \"usage: \" + \"run\", \"a\" + \"b\" + label\n}\n";

    const python = "def usage(label):\n    a = 'a' 'b' + 'c' 'd' + 'e'\n" ++
        "    b = 'a' + 'b'.upper()\n    c = 'a' + 'b' * label\n" ++
        "    d = f'{label}' + 'b'\n    e = label * 'a' + 'b'\n" ++
        "    return a, b, c, d, e\n";

    try testing.expect_anchors(@This(), .go, go, &.{.{ 4, 38 }});

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 3, 15 },
        .{ 3, 13 },
        .{ 4, 13 },
        .{ 4, 19 },
        .{ 5, 9 },
        .{ 5, 20 },
        .{ 6, 15 },
        .{ 6, 21 },
    });
}

test "a python constructor called through its module is reported" {
    const source = "import builtins\nimport collections\n\n\ndef work(ys, orders):\n" ++
        "    a = collections.deque()\n    b = builtins.list(ys)\n    c = deque()\n" ++
        "    d = orders.list(ys)\n    return a, b, c, d\n";

    try expect_count(.python, source, 3);
}

test "a zig create with value arguments or in a plain type position is quiet" {
    const quiet = "fn work(bus: anytype, clock: anytype, payload: Payload, time_ms: u64)" ++
        " Event {\n" ++
        "    bus.emit(&Event.create(payload, clock.now()));\n" ++
        "    bus.emit(&Event.create(payload, time_ms));\n" ++
        "    const event: Event = Event.create(payload);\n" ++
        "    _ = event;\n" ++
        "    return Event.create(payload);\n}\n";

    const loud = "fn work(gpa: Allocator) !*Event {\n" ++
        "    const event = try gpa.create(Event);\n" ++
        "    _ = event;\n    return gpa.create(Event);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, loud, 2);
}

test "a zig void call in a switch prong, branch, defer, or while continue is quiet" {
    const quiet = "fn work(cmd: Cmd, ready: bool, header: *Header, list: *List) void {\n" ++
        "    switch (cmd) {\n        .resize => header.resize(1, 2),\n        else => {},\n" ++
        "    }\n    if (ready) list.append(1) else list.append(2);\n" ++
        "    defer list.append(1);\n    while (ready) : (list.append(1)) {}\n}\n";

    const loud = "fn work(cmd: Cmd, ready: bool, list: *List) !void {\n" ++
        "    const a = if (ready) list.append(1) else list.append(2);\n" ++
        "    const b = switch (cmd) {\n" ++
        "        .resize => if (ready) list.append(1) else list.append(2),\n" ++
        "        else => {},\n    };\n    try a;\n    try b;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, loud, 4);
}

test "a zig call beyond std arity or ending in NonAlloc is quiet" {
    const quiet = "fn work(selection: *Selection, window: *Window, atom: *Atom) !void {\n" ++
        "    try selection.put(window, kind, 31, 8, \"text\", .replace);\n" ++
        "    try window.resize(640, 480, pass, .fifo);\n" ++
        "    _ = try atom.resolveNonAlloc(code);\n}\n";

    const loud = "fn work(gpa: Allocator, map: *Map, list: *List) !void {\n" ++
        "    try map.put(gpa, 1, 2);\n    try list.resize(gpa, 16);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, loud, 2);
}

test "missing zig std allocation calls and allocator-argument calls report" {
    const source = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n\n" ++
        "fn work(gpa: Allocator, alloc: anytype, io: std.Io, reader: anytype, dir: anytype,\n" ++
        "    list: anytype, writer: anytype, buf: []u8, src: [:0]const u8) !void {\n" ++
        "    _ = try std.process.run(alloc, io, .{});\n" ++
        "    _ = try reader.allocRemaining(alloc, .unlimited);\n" ++
        "    _ = try std.json.parseFromSliceLeaky(u32, alloc, src, .{});\n" ++
        "    _ = try dir.readFileAllocOptions(alloc, \"a\", 16, null, .@\"1\", null);\n" ++
        "    _ = try std.unicode.utf8ToUtf16LeAllocZ(alloc, src);\n" ++
        "    _ = try std.zig.Ast.parse(alloc, src, .zig);\n" ++
        "    _ = try dir.walk(alloc);\n" ++
        "    _ = alloc.remap(buf, 64);\n" ++
        "    try list.print(gpa, \"{d}\", .{1});\n" ++
        "    try writer.print(\"{d}\", .{1});\n}\n";

    try expect_count(.zig, source, 9);
}

test "a zig single-segment alias of a std allocation function reports" {
    const source = "const std = @import(\"std\");\nconst allocPrint = std.fmt." ++
        "allocPrint;\n" ++
        "const join = std.mem.join;\n\n" ++
        "fn work(gpa: anytype, parts: []const []const u8) !void {\n" ++
        "    const local_join = std.mem.join;\n" ++
        "    _ = try allocPrint(gpa, \"{d}\", .{1});\n" ++
        "    _ = try join(gpa, \",\", parts);\n" ++
        "    _ = try local_join(gpa, \",\", parts);\n}\n";

    try expect_count(.zig, source, 3);
}

test "a zig growth method taking an io handle or called on std.Io.Queue is quiet" {
    const quiet = "const std = @import(\"std\");\n\n" ++
        "fn send(io: std.Io, queue: *std.Io.Queue(u32), items: []const u32) !void {\n" ++
        "    _ = try queue.put(io, items, 1);\n}\n\n" ++
        "fn other(runtime: std.Io, channel: anytype, items: []const u32) !void {\n" ++
        "    _ = try channel.put(runtime, items, 1);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a zig allocation from a FixedBufferAllocator is quiet" {
    const quiet = "const std = @import(\"std\");\n\n" ++
        "fn format(buffer: []u8, count: usize) ![]u8 {\n" ++
        "    var fixed = std.heap.FixedBufferAllocator.init(buffer);\n" ++
        "    const fba = fixed.allocator();\n" ++
        "    const a = try std.fmt." ++
        "allocPrint(fixed.allocator(), \"{d}\", .{count});\n" ++
        "    const b = try fba.alloc(u8, 8);\n" ++
        "    _ = b;\n    return a;\n}\n";

    const backing = "const std = @import(\"std\");\n\n" ++
        "fn format(gpa: std.mem.Allocator, count: usize) ![]u8 {\n" ++
        "    const buffer = try gpa.alloc(u8, 64);\n" ++
        "    var fixed = std.heap.FixedBufferAllocator.init(buffer);\n" ++
        "    return try std.fmt." ++ "allocPrint(fixed.allocator(), \"{d}\", .{count});\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, backing, &.{.{ 4, 24 }});
}

test "a zig call unwrapped as an optional or compared with null is quiet" {
    const quiet = "fn work(cache: *Cache, message: Message) void {\n" ++
        "    if (cache.insert(message)) |evicted| release(evicted);\n" ++
        "    const prev = cache.insert(message);\n" ++
        "    if (prev) |evicted| release(evicted);\n" ++
        "    if (cache.insert(message) != null) release_any();\n" ++
        "    const held = cache.insert(message);\n" ++
        "    if (held == null) return;\n}\n";

    const loud = "fn work(cache: *Cache, message: Message) !void {\n" ++
        "    if (cache.insert(message)) |evicted| release(evicted) else |err| return err;\n" ++
        "    const prev = cache.insert(message);\n" ++
        "    if (prev) |evicted| release(evicted) else |err| return err;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, loud, 2);
}

test "a python constant list or set after in and a fieldless f-string are quiet" {
    const quiet = "def work(x):\n    if x in [\"a\", \"b\"]:\n        return f\"Orders\"\n" ++
        "    if x not in [\"a\", \"b\"]:\n        return f\"\"\n" ++
        "    if x in {\"a\", \"b\"}:\n        return 1\n" ++
        "    for item in [1, 2, 3]:\n        pass\n    return 0\n";

    const loud = "def work(x, first, second):\n    if x in [first, second]:\n" ++
        "        return f\"Orders: {first}\"\n    if x in {\"a\": 1}:\n" ++
        "        return t\"Orders\"\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 4);
}

test "a python non-str join or multi-argument copy is quiet" {
    const quiet = "def work(thread, process, source, target, Order, Item):\n" ++
        "    thread.join(timeout=5)\n    process.join(5)\n" ++
        "    select(Order).join(Item, Order.id == Item.order_id)\n" ++
        "    shutil.copy(source, target)\n";

    const loud = "def work(names, rows):\n    a = \", \".join(names)\n    b = rows.copy()\n" ++
        "    return a, b\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 2);
}

test "additional python allocation calls, methods, and percent formatting report" {
    const source = "def work(rows, names, more, table, name, row):\n" ++
        "    a = defaultdict(list)\n    b = Counter(rows)\n    c = OrderedDict()\n" ++
        "    d = dict.fromkeys(names)\n    e = frozenset(names)\n    f = bytes(9)\n" ++
        "    g = \"{}\".format(name)\n    h = \"%s\" % name\n    rows.extend(more)\n" ++
        "    rows.insert(0, row)\n    names.add(name)\n    table.update(more)\n" ++
        "    table.setdefault(name, 1)\n    mod = len(rows) % 2\n" ++
        "    return a, b, c, d, e, f, g, h, mod\n";

    try expect_count(.python, source, 13);
}

test "a python local annotation, mapping pattern, and del slice are quiet" {
    const quiet = "def work(value, data, rows):\n" ++
        "    callback: Callable[[int], str] = value\n" ++
        "    match data:\n        case {\"a\": 1}:\n            pass\n" ++
        "    del rows[1:]\n    return callback\n";

    const loud = "def work(rows, table):\n" ++
        "    callback: Callable[[int], str] = [1]\n" ++
        "    del table[rows[1:]]\n    return callback\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 2);
}

test "TIGER-1892 a slice that del removes on a continuation line is quiet" {
    const quiet = "def work(rows, table):\n    del rows[1:], \\\n        table[1:]\n";
    const loud = "def work(rows, table):\n    del table[\n        rows[1:]\n    ]\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 1);
}

test "a python multi-dimensional slice index is quiet" {
    const quiet = "def work(rows, image):\n    a = rows[:, 0]\n    b = image[:8, :8]\n" ++
        "    return a, b\n";

    const loud = "def work(rows):\n    return rows[:3]\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 1);
}

test "a django lazy queryset slice without a step is quiet" {
    const quiet = "def work(User, qs):\n" ++
        "    a = User.objects.order_by(\"-date_joined\")[:10]\n" ++
        "    b = qs.filter(active=True)[:5]\n    c = qs.exclude(deleted=True)[:5]\n" ++
        "    d = qs.all()[:5]\n    e = qs.values(\"id\")[:5]\n" ++
        "    f = qs.select_related(\"owner\")[:5]\n    return a, b, c, d, e, f\n";

    const loud = "def work(User, rows):\n" ++
        "    a = User.objects.order_by(\"-date_joined\")[:10:2]\n" ++
        "    b = rows[:10]\n    return a, b\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, loud, 2);
}

test "a zig foreign type or typed decl-literal init never wakes a local init" {
    const quiet = "const std = @import(\"std\");\nconst Clock = @import(\"clock.zig\");\n" ++
        "const other = @import(\"other.zig\");\n" ++
        "const Allocator = std.mem.Allocator;\n\nconst Parser = struct {\n    buf: []u8,\n\n" ++
        "    fn init(gpa: Allocator) !Parser {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "fn run(gpa: Allocator) void {\n    const a = Clock.init(1);\n" ++
        "    var arena = std.heap.ArenaAllocator.init(gpa);\n" ++
        "    const b: Clock = .init(1);\n    var c: Clock = undefined;\n" ++
        "    c = .init(1);\n    const d = other.Parser.init(1);\n" ++
        "    const e = @import(\"clock.zig\").init(1);\n" ++
        "    _ = .{ a, &arena, b, c, d, e };\n}\n";

    const direct = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n\n" ++
        "const Parser = struct {\n    buf: []u8,\n\n    fn init(gpa: Allocator) !Parser {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "fn run(gpa: Allocator) !void {\n    const parser = try Parser.init(gpa);\n" ++
        "    _ = parser;\n}\n";

    const declaration_literal = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\n" ++
        "const Parser = struct {\n    buf: []u8,\n\n    fn init(gpa: Allocator) !Parser {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "fn run(gpa: Allocator) !void {\n    const parser: Parser = try .init(gpa);\n" ++
        "    _ = parser;\n}\n";

    const infallible = "const std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n\n" ++
        "const Parser = struct {\n    buf: []u8,\n\n    fn init(gpa: Allocator) Parser {\n" ++
        "        return .{ .buf = gpa.alloc(u8, 16) catch unreachable };\n    }\n};\n\n" ++
        "fn run(gpa: Allocator) void {\n    const parser: Parser = .init(gpa);\n" ++
        "    _ = parser;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, direct, &.{ .{ 8, 30 }, .{ 13, 24 } });
    try testing.expect_anchors(@This(), .zig, declaration_literal, &.{ .{ 8, 30 }, .{ 13, 32 } });
    try testing.expect_anchors(@This(), .zig, infallible, &.{.{ 8, 26 }});
}

test "a zig constant alias of std.testing.allocator is quiet" {
    const file_scope = "const std = @import(\"std\");\n" ++
        "const allocator = std.testing.allocator;\n\npub fn helper(count: usize) ![]u8 {\n" ++
        "    return allocator.alloc(u8, count);\n}\n";

    const local_scope = "const std = @import(\"std\");\n\npub fn helper(count: usize) ![]u8 {\n" ++
        "    const allocator = std.testing.allocator;\n" ++
        "    return allocator.alloc(u8, count);\n}\n";

    const chained = "const std = @import(\"std\");\nconst testing = std.testing;\n" ++
        "const t = std.testing;\nconst gpa = testing.allocator;\n" ++
        "const typed: std.mem.Allocator = std.testing.allocator;\n\n" ++
        "pub fn helper(list: anytype, count: usize) ![]u8 {\n    const local = gpa;\n" ++
        "    const a = try gpa.alloc(u8, count);\n    const b = try local.alloc(u8, count);\n" ++
        "    const c = try t.allocator.alloc(u8, count);\n" ++
        "    const d = try typed.alloc(u8, count);\n    try list.append(typed, 1);\n" ++
        "    _ = try std.fmt." ++ "allocPrint(typed, \"{d}\", .{count});\n" ++
        "    _ = try Parser.init(typed);\n    _ = .{ a, b, c };\n    return d;\n}\n";

    const non_testing = "const std = @import(\"std\");\nconst other = @import(\"other.zig\");\n" ++
        "const page = std.heap.page_allocator;\nconst allocator = std.testing.allocator;\n" ++
        "const foreign_gpa = other.allocator;\n\npub fn work(count: usize) ![]u8 {\n" ++
        "    const a = try page.alloc(u8, count);\n" ++
        "    const b = try foreign_gpa.alloc(u8, count);\n" ++
        "    var mutable = std.testing.allocator;\n    const c = try mutable.alloc(u8, count);\n" ++
        "    _ = .{ a, b };\n    return c;\n}\n\n" ++
        "pub fn shadowed(allocator: std.mem.Allocator, count: usize) ![]u8 {\n" ++
        "    return allocator.alloc(u8, count);\n}\n";

    const foreign_testing = "const testing = @import(\"other.zig\");\n" ++
        "const gpa = testing.allocator;\n\npub fn work(count: usize) ![]u8 {\n" ++
        "    return gpa.alloc(u8, count);\n}\n";

    try testing.expect_quiet(@This(), .zig, file_scope);
    try testing.expect_quiet(@This(), .zig, local_scope);
    try testing.expect_quiet(@This(), .zig, chained);
    try expect_count(.zig, non_testing, 4);
    try expect_count(.zig, foreign_testing, 1);
}

test "a zig init called only from a test helper stays initialization" {
    const direct_helper = "const std = @import(\"std\");\n\npub const Workspace = struct {\n" ++
        "    buf: []u8,\n\n    pub fn init(gpa: std.mem.Allocator) !Workspace {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "fn scanned() !Workspace {\n    return try Workspace.init(std.testing.allocator);\n}\n\n" ++
        "test \"scans\" {\n    const ws = try scanned();\n" ++
        "    std.testing.allocator.free(ws.buf);\n}\n";

    const nested_helper = "const std = @import(\"std\");\n\npub const Workspace = struct {\n" ++
        "    buf: []u8,\n\n    pub fn init(gpa: std.mem.Allocator) !Workspace {\n" ++
        "        return .{ .buf = try load_pool(gpa) };\n    }\n};\n\n" ++
        "fn load_pool(gpa: std.mem.Allocator) ![]u8 {\n    return try gpa.alloc(u8, 16);\n}\n\n" ++
        "fn inner() !Workspace {\n    const extra = try load_pool(std.testing.allocator);\n" ++
        "    std.testing.allocator.free(extra);\n" ++
        "    return try Workspace.init(std.testing.allocator);\n}\n\n" ++
        "fn outer() !Workspace {\n    return try inner();\n}\n\ntest \"scans\" {\n" ++
        "    const ws = try outer();\n    std.testing.allocator.free(ws.buf);\n}\n";

    const run_caller = "const std = @import(\"std\");\n\npub const Workspace = struct {\n" ++
        "    buf: []u8,\n\n    pub fn init(gpa: std.mem.Allocator) !Workspace {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "pub fn open(gpa: std.mem.Allocator) !Workspace {\n" ++
        "    return try Workspace.init(gpa);\n}\n\nfn scanned() !Workspace {\n" ++
        "    return try Workspace.init(std.testing.allocator);\n}\n\ntest \"scans\" {\n" ++
        "    const ws = try scanned();\n    std.testing.allocator.free(ws.buf);\n}\n";

    const parameter_helper = "const std = @import(\"std\");\n\npub const Workspace = struct {\n" ++
        "    buf: []u8,\n\n    pub fn init(gpa: std.mem.Allocator) !Workspace {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "fn scanned(gpa: std.mem.Allocator) !Workspace {\n" ++
        "    return try Workspace.init(gpa);\n}\n\ntest \"scans\" {\n" ++
        "    const ws = try scanned(std.testing.allocator);\n" ++
        "    std.testing.allocator.free(ws.buf);\n}\n";

    try testing.expect_quiet(@This(), .zig, direct_helper);
    try testing.expect_quiet(@This(), .zig, parameter_helper);
    try testing.expect_quiet(@This(), .zig, nested_helper);
    try testing.expect_anchors(@This(), .zig, run_caller, &.{ .{ 7, 30 }, .{ 12, 16 } });
}

test "TIGER-1368 an odin core procedure that takes an allocator is reported by its import" {
    const source =
        \\package p
        \\
        \\import "core:fmt"
        \\import "core:slice"
        \\import text "core:strings"
        \\
        \\work :: proc(s: string, numbers: []int, raw: []byte) {
        \\    one := text.split_lines_n(s, 2)
        \\    two := text.split_lines_after(s)
        \\    three := text.clone_from_bytes(raw)
        \\    four := text.reverse(s)
        \\    five, _ := text.remove_all(s, "x")
        \\    six := slice.to_dynamic(numbers)
        \\    seven := text.expand_tabs(s, 4)
        \\    eight := text.trim_space(s)
        \\    nine := slice.contains(numbers, 1)
        \\    fmt.println(one, two, three, four, five, six, seven, eight, nine)
        \\}
        \\
        \\main :: proc() {
        \\    for i in 0 ..< 3 {
        \\        work("a", {i}, {0})
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 8, 17 },
        .{ 9, 17 },
        .{ 10, 19 },
        .{ 11, 18 },
        .{ 12, 21 },
        .{ 13, 18 },
        .{ 14, 19 },
    });
}

test "TIGER-1368 an odin package of the project named strings allocates nothing by its name" {
    const source =
        \\package p
        \\
        \\import strings "../strings"
        \\
        \\work :: proc(s: string) {
        \\    held := strings.clone(s)
        \\    _ = held
        \\}
        \\
        \\main :: proc() {
        \\    for {
        \\        work("a")
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .odin, source);
}

test "TIGER-1901 an odin core procedure with a default allocator is reported by its import" {
    const source =
        \\package p
        \\
        \\import "core:bytes"
        \\import "core:encoding/json"
        \\import "core:math/big"
        \\import "core:path/filepath"
        \\import "core:path/slashpath"
        \\import "core:slice"
        \\import work_queue "core:container/queue"
        \\
        \\work :: proc(raw: []byte, path: string, a: ^big.Int, pending: ^work_queue.Queue(int)) {
        \\    one := bytes.clone(raw)
        \\    two := bytes.join({raw, one}, nil)
        \\    three, _ := json.parse(raw)
        \\    big.add(a, a, a)
        \\    four, _ := filepath.join({path, path})
        \\    work_queue.init(pending)
        \\    five := bytes.trim_space(raw)
        \\    six := big.int_is_zero(a)
        \\    seven := slashpath.base(path)
        \\    bytes.buffer_destroy(nil)
        \\    json.destroy_value(three)
        \\    eight := slice.contains(raw, 1)
        \\    use(two, four, five, six, seven, eight)
        \\}
        \\
        \\main :: proc() {
        \\    for {
        \\        work(nil, "a", nil, nil)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 12, 18 },
        .{ 13, 18 },
        .{ 14, 22 },
        .{ 15, 9 },
        .{ 16, 25 },
        .{ 17, 16 },
    });
}

test "TIGER-1901 an odin value named as a core package allocates nothing by its name" {
    const source =
        \\package p
        \\
        \\Queue :: struct { init: proc(count: int) }
        \\Held :: struct { bytes: struct { clone: proc(raw: []u8) -> []u8 }, queue: Queue }
        \\
        \\work :: proc(queue: Queue, held: Held, raw: []u8) {
        \\    queue.init(1)
        \\    held.queue.init(1)
        \\    _ = held.bytes.clone(raw)
        \\}
        \\
        \\main :: proc() {
        \\    for {
        \\        work({}, {}, nil)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .odin, source);
}

test {
    _ = @import("no_dynamic_alloc_languages_test.zig");
    _ = @import("no_dynamic_alloc_test.zig");
    _ = @import("no_dynamic_alloc_zig_test.zig");
    _ = escape_rule;
    _ = language_rule;
    _ = script_rule;
}
