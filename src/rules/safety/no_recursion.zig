const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const callbacks = @import("no_recursion_callbacks.zig");
const no_recursion_aliases = @import("no_recursion_aliases.zig");
const no_recursion_cross_file = @import("no_recursion_cross_file.zig");
const no_recursion_cycles = @import("no_recursion_cycles.zig");
const no_recursion_javascript = @import("no_recursion_javascript.zig");
const no_recursion_mentions = @import("no_recursion_mentions.zig");
const no_recursion_python = @import("no_recursion_python.zig");
const no_recursion_rust = @import("no_recursion_rust.zig");
const no_recursion_zig = @import("no_recursion_zig.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Call = scylla.View.Call;
const Callable = scylla.View.Function;
const Context = @import("../context.zig");
const Function = scylla.Calls.Function;
const Language = scylla.Language;
const Mentions = no_recursion_mentions.Mentions;
const Parameter = scylla.View.Parameter;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const RustMethods = no_recursion_rust.Methods;
const RustResolver = @import("../rust_resolver.zig");
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const UnpackSlot = no_recursion_python.UnpackSlot;
const View = scylla.View;
const frame_depth_max = scylla.limits.parse_depth_max;
const parameter_count_max = scylla.limits.parameter_count_max;

const AttributeAccess = enum {
    delete,
    ignore,
    read,
    read_write,
    write,
};

const CycleBits = struct {
    words: [cycle_node_count_max / 64]u64 = @splat(0),

    fn has(bits: *const CycleBits, index: u32) bool {
        assert(bits.words.len == cycle_node_count_max / 64);

        if (index >= cycle_node_count_max) return false;

        const word = bits.words[index >> 6];
        const shift: u6 = @intCast(index & 63);

        return (word & (@as(u64, 1) << shift)) != 0;
    }

    fn set(bits: *CycleBits, index: u32) void {
        assert(index < cycle_node_count_max);
        assert(bits.words.len == cycle_node_count_max / 64);

        const shift: u6 = @intCast(index & 63);

        bits.words[index >> 6] |= @as(u64, 1) << shift;

        assert(bits.has(index));
    }
};

pub const EdgeTables = union(enum) {
    none,
    python: *const PythonTables,
    rust: *RustMethods,
};

pub const ExtraEdge = struct {
    call: Span,
    source: u32,
    target: u32,
};

pub const ExtraGraph = struct {
    base_filtered: bool = false,
    cross_file: CycleBits = .{},
    edge_count: u32 = 0,
    edges: [extra_edge_count_max]ExtraEdge = undefined,
    recursive: CycleBits = .{},

    fn is_recursive(graph: *const ExtraGraph, function: *const Function, position: u32) bool {
        assert(graph.edge_count <= extra_edge_count_max);
        assert(position < std.math.maxInt(u32));

        if (graph.base_filtered) return graph.recursive.has(position);
        return function.recursive or graph.recursive.has(position);
    }

    pub fn mark(graph: *ExtraGraph, position: u32) void {
        assert(graph.edge_count <= extra_edge_count_max);
        assert(position < cycle_node_count_max);

        graph.recursive.set(position);
    }

    pub fn mark_cross_file(graph: *ExtraGraph, position: u32) void {
        assert(graph.edge_count <= extra_edge_count_max);
        assert(position < std.math.maxInt(u32));

        if (position >= cycle_node_count_max) return;

        graph.recursive.set(position);
        graph.cross_file.set(position);
    }

    pub fn push(graph: *ExtraGraph, context: *const Context, edge: ExtraEdge) void {
        const functions = context.tables.functions();

        assert(edge.source < functions.len);
        assert(edge.target < functions.len);
        assert(edge.call.end() <= context.source.len);

        if (edge.source >= cycle_node_count_max) return;
        if (edge.target >= cycle_node_count_max) return;
        if (graph.edge_count >= extra_edge_count_max) return;

        for (context.tables.edges_of(&functions[edge.source])) |existing| {
            if (existing.target != edge.target) continue;
            if (existing.call.offset == edge.call.offset) return;
        }

        for (graph.edges[0..graph.edge_count]) |existing| {
            if (existing.source != edge.source) continue;
            if (existing.target != edge.target) continue;
            if (existing.call.offset == edge.call.offset) return;
        }

        graph.edges[graph.edge_count] = edge;
        graph.edge_count += 1;
    }

    pub fn slice(graph: *const ExtraGraph) []const ExtraEdge {
        assert(graph.edge_count <= extra_edge_count_max);

        return graph.edges[0..graph.edge_count];
    }
};

const InstantiationOutcome = enum {
    advance,
    cycle,
    skip,
};

const PythonCallSite = struct {
    call: Span,
    caller: u32,
};

const PythonCallableWork = struct {
    expression: PythonView,
    hop: u8,
};

const PythonClass = struct {
    base_count: u8 = 0,
    bases: [python_base_count_max]u16 = undefined,
    body_node: u32,
    dataclass: bool = false,
    django_model: bool,
    enclosing_class: u16 = python_class_none,
    name: Span,
    node: u32,
};

const PythonClassSet = struct {
    classes: [python_narrow_class_max]u16 = undefined,
    count: u32 = 0,

    fn push(set: *PythonClassSet, class_index: u16) void {
        assert(set.count <= python_narrow_class_max);
        assert(class_index < python_class_count_max);

        for (set.classes[0..set.count]) |existing| {
            if (existing == class_index) return;
        }

        if (set.count >= python_narrow_class_max) return;

        set.classes[set.count] = class_index;
        set.count += 1;
    }
};

const PythonDecorator = struct {
    kind: Kind,
    target_name: ?Span = null,

    const Kind = enum {
        class_method,
        other,
        property_deleter,
        property_getter,
        property_setter,
        skip,
        static_method,
    };
};

const PythonDefaultReverse = struct {
    one_to_one: bool,
    owner_class: u16,
    target_class: u16,
};

const PythonEdgeMatch = union(enum) {
    follow: PythonView,
    matched,
    rejected,
};

const PythonExprOutcome = union(enum) {
    base: PythonType,
    expand,
    failed,
    next: PythonView,
};

const PythonInference = struct {
    counters: StepCounters,
    expression: PythonView,
    steps: [expression_step_max]PythonStep,

    fn popped(state: *const PythonInference) PythonInference {
        assert(state.counters.step_count > 0);
        assert(state.counters.step_count <= expression_step_max);

        var next = state.*;

        next.counters.step_count -= 1;

        return next;
    }

    fn step_last(state: *const PythonInference) ?PythonStep {
        const count = state.counters.step_count;

        assert(count <= expression_step_max);

        if (count == 0) return null;
        return state.steps[count - 1];
    }
};

const PythonInferences = struct {
    count: u32 = 0,
    items: [expression_pending_max]PythonInference = undefined,

    fn pop(pending: *PythonInferences) ?PythonInference {
        assert(pending.count <= expression_pending_max);

        if (pending.count == 0) return null;

        pending.count -= 1;

        return pending.items[pending.count];
    }

    fn push(pending: *PythonInferences, state: *const PythonInference) void {
        assert(pending.count <= expression_pending_max);
        assert(state.counters.step_count <= expression_step_max);

        if (pending.count == expression_pending_max) return;

        pending.items[pending.count] = state.*;
        pending.count += 1;
    }

    fn push_element(
        pending: *PythonInferences,
        state: *const PythonInference,
        element: PythonView,
    ) void {
        assert(pending.count <= expression_pending_max);
        assert(element.index() > state.expression.index());

        const count = state.counters.step_count;
        if (count == expression_step_max) return;

        var next = state.*;

        if (element.kind() == .starred) {
            next.expression = element.child_first() orelse return;
            next.steps[count] = .collect;
        } else {
            next.expression = element;
            next.steps[count] = .wrap_collection;
        }

        next.counters.step_count = count + 1;

        pending.push(&next);
    }
};

const PythonInferred = union(enum) { expand, failed, found: PythonType };

const PythonField = struct {
    class_index: u16,
    field_type: PythonType,
    name: Span,
};

const PythonGetattrTarget = struct {
    name: []const u8,
    receiver: PythonView,
};

const PythonLocalStep = union(enum) {
    none,
    resolved: PythonType,
    unwind: struct {
        expression: PythonView,
        step: ?PythonStep,
    },
};

const PythonMethod = struct {
    class_index: u16,
    is_async: bool = false,
    kind: PythonMethodKind,
    name: Span,
    returns: ?PythonType,
    row: u32,
};

const PythonMethodKind = enum(u8) {
    class_method,
    method,
    property_deleter,
    property_getter,
    property_setter,
    static_method,
};

const PythonMethodOwner = struct {
    class_index: u16,
    function: PythonView,
};

const PythonNarrowOutcome = union(enum) {
    found: PythonClassSet,
    none,
    stop,
};

const PythonNarrowStep = struct {
    child: PythonView,
    parent: PythonView,
    target: PythonView,
};

const PythonSeqUnwrap = struct {
    class_index: u16,
    depth: u8,
};

const PythonStep = union(enum) {
    attribute: Span,
    await_unwrap,
    collect,
    construct,
    enumerate,
    iterator_element,
    iterator_pair: u1,
    method_call: Span,
    subscript: ?u1,
    subscript_last,
    type_of,
    unpack: UnpackSlot,
    wrap_collection,
};

const PythonTables = struct {
    class_count: u32 = 0,
    classes: [python_class_count_max]PythonClass = undefined,
    field_count: u32 = 0,
    fields: [python_field_count_max]PythonField = undefined,
    has_properties: bool = false,
    mentions: *Mentions,
    method_count: u32 = 0,
    methods: [python_method_count_max]PythonMethod = undefined,
    overflowed: bool = false,
    reverse_count: u32 = 0,
    reverses: [python_reverse_count_max]PythonDefaultReverse = undefined,
    source: []const u8,
};

const PythonType = struct {
    class_index: u16,
    coroutine: bool = false,
    depth: u8 = 0,
    dynamic: bool = true,
    kind: Kind,
    value_class: u16 = python_class_none,
    value_depth: u8 = 0,
    value_kind: ValueKind = .instance,

    const Kind = enum(u8) {
        class_object,
        collection,
        instance,
        mapping,
        pair,
        pair_collection,
        queryset,
        super_object,
    };

    const ValueKind = enum(u8) {
        instance,
        mapping,
    };
};

const SplitParts = struct {
    count: u32 = 0,
    items: [split_part_count_max][]const u8 = undefined,
    overflowed: bool = false,

    const split_part_count_max: u32 = 8;
};

const StepCounters = struct {
    hop_count: u32 = 0,
    step_count: u32 = 0,
};

const SubscriptParts = struct {
    head: []const u8,
    inner: []const u8,
};

const UnwrapUnion = union(enum) {
    absent,
    ambiguous,
    single: []const u8,
};

const PythonTargetValue = struct {
    slot: ?UnpackSlot,
    target: PythonView,
    value: PythonView,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use only very simple, explicit control flow for clarity. Do not use " ++
                "recursion to ensure that all executions that should be bounded are bounded.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 1: \"Restrict all code to very simple control flow " ++
                "constructs\" and \"do not use goto statements, setjmp or longjmp constructs, " ++
                "and direct or indirect recursion.\"",
        },
    },
    .code = "TS001",
    .default_on = true,
    .description = "A function does not call itself, so stack usage is bounded by the call " ++
        "graph rather than by the input.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-recursion",
    .severity = .@"error",
    .summary = "A function must not call itself, directly or through a cycle",
    .url = "",
};

const address_level_max: u32 = 8;
const address_operator = "&";
const alias_hop_max: u32 = 4;
const comptime_word = "comptime";
pub const cycle_node_count_max: u32 = 8_192;
const exporting_words = [_][]const u8{ "export", "pub" };
const expression_attempt_max: u32 = 64;
const expression_pending_max: u32 = 16;
const expression_step_max: u32 = 16;
pub const extra_edge_count_max: u32 = 1_024;
const forwarding_builtin = "@call";
const instantiation_search_max: u32 = 64;
const method_kind_any: ?PythonMethodKind = null;
const python_alias_site_max: u32 = 16;
const python_base_count_max: u32 = 8;
const python_callable_work_max: u32 = 32;
const python_class_count_max: u32 = 128;
const python_class_none: u16 = std.math.maxInt(u16);
const python_field_count_max: u32 = 512;
const python_method_count_max: u32 = 512;
const python_narrow_class_max: u32 = 8;
const python_narrow_work_max: u32 = 16;
const python_reverse_count_max: u32 = 64;
const try_mark = "?";
const type_peel_max: u32 = 8;
const type_word = "type";

const python_collection_types = [_][]const u8{
    "AbstractSet",
    "AsyncIterable",
    "AsyncIterator",
    "Collection",
    "Deque",
    "FrozenSet",
    "Iterable",
    "Iterator",
    "List",
    "MutableSequence",
    "MutableSet",
    "Sequence",
    "Set",
    "deque",
    "frozenset",
    "list",
    "set",
};

const python_mapping_types = [_][]const u8{
    "DefaultDict",
    "Dict",
    "Mapping",
    "MutableMapping",
    "OrderedDict",
    "defaultdict",
    "dict",
};

const python_passthrough_calls = [_][]const u8{
    "frozenset",
    "iter",
    "list",
    "reversed",
    "set",
    "sorted",
    "tuple",
};

const python_queryset_chains = [_][]const u8{
    "all",
    "annotate",
    "defer",
    "distinct",
    "exclude",
    "filter",
    "iterator",
    "none",
    "only",
    "order_by",
    "prefetch_related",
    "reverse",
    "select_related",
    "using",
};

const python_queryset_singles = [_][]const u8{ "earliest", "first", "get", "last", "latest" };

const python_special_generics = [_][]const u8{
    "Awaitable",
    "Callable",
    "Coroutine",
    "Literal",
    "QuerySet",
    "Tuple",
    "Type",
    "tuple",
    "type",
};

const python_tuple_names = [_][]const u8{ "Tuple", "tuple" };
const python_type_names = [_][]const u8{ "Type", "type" };

const python_wrapper_types = [_][]const u8{
    "ClassVar",
    "Final",
    "NotRequired",
    "Optional",
    "Required",
};

comptime {
    assert(cycle_node_count_max % 64 == 0);
    assert(@sizeOf(ExtraEdge) == 16);
    assert(@sizeOf(CycleBits) == cycle_node_count_max / 8);
    assert(@sizeOf(PythonType) <= 16);
}

pub fn run(context: *const Context, sink: *Sink) void {
    const functions = context.tables.functions();
    var extra: ExtraGraph = .{};

    assert(functions.len <= std.math.maxInt(u32));

    switch (context.front.language) {
        .go, .odin => no_recursion_aliases.edges_collect(context, &extra),
        .javascript, .typescript => no_recursion_javascript.edges_collect(context, &extra),
        .python => return python_run_with_tables(context, sink, &extra),
        .rust => return rust_run(context, sink, &extra),
        .zig => no_recursion_zig.edges_collect(context, &extra),
        else => {},
    }

    finish_run(context, sink, &extra, .none);
}

fn python_run_with_tables(context: *const Context, sink: *Sink, extra: *ExtraGraph) void {
    assert(context.front.language == .python);
    assert(extra.edge_count == 0);

    var mentioned: [no_recursion_mentions.mention_count_max]Mentions.Mention = undefined;
    var mentions: Mentions = .{ .rows = &mentioned };
    var tables: PythonTables = .{ .mentions = &mentions, .source = context.source };

    python_edges_collect(context, &tables, extra);

    extra.base_filtered = python_holds_a_spurious_edge(context, &tables);

    finish_run(context, sink, extra, .{ .python = &tables });
}

fn python_holds_a_spurious_edge(context: *const Context, tables: *const PythonTables) bool {
    assert(context.front.language == .python);
    assert(context.tables.functions().len <= std.math.maxInt(u32));

    for (context.tables.functions()) |*function| {
        for (context.tables.edges_of(function)) |edge| {
            if (!python_base_edge_valid(context, tables, edge)) return true;
        }
    }

    return false;
}

fn rust_run(context: *const Context, sink: *Sink, extra: *ExtraGraph) void {
    assert(context.front.language == .rust);
    assert(extra.edge_count == 0);

    var resolver: RustResolver = .{ .context = context };
    var declared: RustMethods = .{ .context = context, .scope = .{ .declared = &resolver } };

    no_recursion_aliases.edges_collect(context, extra);
    no_recursion_rust.edges_collect(&resolver, &declared, extra);

    extra.base_filtered = for (context.tables.functions()) |*function| {
        const may_recur = function.recursive or extra.edge_count > 0;
        if (!may_recur) continue;

        const method = context.view(function.node).rust;
        if (no_recursion_rust.implements_a_trait(method)) break true;
    } else false;

    if (extra.base_filtered) resolver.prepare();

    finish_run(context, sink, extra, .{ .rust = &declared });
}

fn finish_run(
    context: *const Context,
    sink: *Sink,
    extra: *ExtraGraph,
    tables: EdgeTables,
) void {
    const functions = context.tables.functions();

    assert(functions.len <= std.math.maxInt(u32));
    assert((context.front.language == .python) == (tables == .python));

    if (extra.base_filtered) {
        no_recursion_cycles.mark(context, extra, tables);
    } else if (extra.edge_count > 0) {
        no_recursion_cycles.mark(context, extra, .none);
    } else {}

    no_recursion_cross_file.mark_cycles(context, extra);

    for (functions, 0..) |*function, position| {
        const index: u32 = @intCast(position);
        if (!extra.is_recursive(function, index)) continue;
        if (function.@"comptime") continue;
        if (instantiates_anew(context, extra, function, index)) continue;
        if (runs_only_at_compile_time(context, function)) continue;
        if (delegates_to_a_namesake(context, extra, function, index)) continue;
        if (reaches_no_namesake(context, extra, function, index)) continue;

        const anchor = anchor_of(context, extra, tables, function, index) orelse continue;
        const name = function.name.text(context.source);

        assert(anchor < context.tokens.len);

        sink.report_formatted(
            context.tokens[anchor].span(),
            "{s} takes part in a call cycle; give it an explicit stack or a bound",
            .{scan.utf8_or(&.{ .bytes = name, .fallback = "the call" })},
        );
    }
}

fn instantiates_anew(
    context: *const Context,
    extra: *const ExtraGraph,
    function: *const Function,
    position: u32,
) bool {
    const functions = context.tables.functions();

    assert(position < functions.len);
    assert(extra.is_recursive(function, position));

    if (context.front.language != .zig) return false;
    if (extra.cross_file.has(position)) return false;

    var reached: [instantiation_search_max]u32 = undefined;
    var count: u32 = 1;

    reached[0] = position;

    for (0..instantiation_search_max) |visit| {
        if (visit == count) return true;

        const caller_index = reached[visit];
        const caller = &functions[caller_index];
        const calling = context.view(caller.node).as_function() orelse return false;

        for (context.tables.edges_of(caller)) |edge| {
            const outcome = instantiation_edge_step(context, extra, &.{
                .calling = calling,
                .count = &count,
                .edge = edge,
                .position = position,
                .reached = &reached,
            });

            if (outcome == .cycle) return false;
        }

        for (extra.slice()) |edge| {
            if (edge.source != caller_index) continue;

            const outcome = instantiation_edge_step(context, extra, &.{
                .calling = calling,
                .count = &count,
                .edge = .{ .call = edge.call, .source = edge.source, .target = edge.target },
                .position = position,
                .reached = &reached,
            });

            if (outcome == .cycle) return false;
        }
    }

    assert(count == instantiation_search_max);

    return true;
}

fn instantiation_edge_step(
    context: *const Context,
    extra: *const ExtraGraph,
    options: *const struct {
        calling: Callable,
        count: *u32,
        edge: scylla.Calls.Edge,
        position: u32,
        reached: *[instantiation_search_max]u32,
    },
) InstantiationOutcome {
    const functions = context.tables.functions();

    assert(options.edge.target < functions.len);
    assert(options.count.* <= instantiation_search_max);

    const callee = &functions[options.edge.target];
    if (!extra.is_recursive(callee, options.edge.target)) return .skip;
    if (callee.@"comptime") return .skip;

    const call = call_of_edge(context, options.edge.call) orelse return .cycle;
    const called = context.view(callee.node).as_function() orelse return .cycle;

    const changed = changes_a_comptime_argument(context, .{
        .call = call,
        .called = called,
        .calling = options.calling,
    });

    if (changed) return .skip;
    if (options.edge.target == options.position) return .cycle;

    const seen = options.reached[0..options.count.*];
    if (std.mem.findScalar(u32, seen, options.edge.target) != null) return .skip;
    if (options.count.* == instantiation_search_max) return .cycle;

    options.reached[options.count.*] = options.edge.target;
    options.count.* += 1;

    return .advance;
}

fn changes_a_comptime_argument(
    context: *const Context,
    options: struct { call: Call, called: Callable, calling: Callable },
) bool {
    assert(options.call.view.span().end() <= context.source.len);
    assert(options.called.view.span().end() <= context.source.len);
    assert(options.calling.view.span().end() <= context.source.len);

    const named = options.call.name_token() orelse return false;
    if (std.mem.eql(u8, context.front_text(named), forwarding_builtin)) return false;

    var parameters = options.called.parameters();
    var arguments = options.call.arguments();
    const parameter_count = parameters.count();
    const argument_count = arguments.count();

    assert(parameter_count <= parameter_count_max);

    if (parameter_count < argument_count) return false;

    const skipped = parameter_count - argument_count;
    if (skipped > @intFromBool(options.call.receiver() != null)) return false;

    for (0..parameter_count) |ordinal| {
        const parameter = parameters.next() orelse return false;
        const argument = if (ordinal < skipped)
            options.call.receiver() orelse return false
        else
            arguments.next() orelse return false;
        if (!is_comptime_parameter(context, parameter)) continue;

        const passed = scan.trim_ascii(argument.text(context.source));
        if (names_a_comptime_parameter(context, options.calling, passed)) continue;
        if (names_a_local_of(context, options.calling, argument)) return true;
        if (guarded_by_a_comptime_parameter(context, options.calling, options.call)) return true;
    }

    return false;
}

fn names_a_local_of(context: *const Context, calling: Callable, argument: View) bool {
    assert(calling.view.span().end() <= context.source.len);
    assert(argument.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    const body = calling.view.span();
    const span = argument.span();

    for (context.tokens[context.lexer_index_from(span.offset)..]) |token| {
        if (token.offset >= span.end()) break;
        if (token.kind != .identifier) continue;

        const index = bindings.reference_bound_named(token.span()) orelse continue;
        const binding = bindings.at(bindings.reference_at(index).resolution.bound);
        if (body.contains(binding.name.offset)) return true;
    }

    return false;
}

fn guarded_by_a_comptime_parameter(context: *const Context, calling: Callable, call: Call) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(calling.view.span().contains(call.view.span().offset));

    const offset = call.view.span().offset;
    var ancestors = call.view.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return false;
        if (held.index() == calling.view.index()) return false;

        switch (held.category()) {
            .branch, .match => {},
            else => continue,
        }

        const condition = held.child_first() orelse continue;
        const span = condition.span();
        if (span.contains(offset)) continue;

        for (context.tokens[context.lexer_index_from(span.offset)..]) |token| {
            if (token.offset >= span.end()) break;
            if (token.kind != .identifier) continue;
            if (names_a_comptime_parameter(context, calling, context.text(token))) return true;
        }
    }

    return false;
}

fn names_a_comptime_parameter(context: *const Context, held: Callable, text: []const u8) bool {
    assert(held.view.span().end() <= context.source.len);
    assert(text.len <= context.source.len);

    var parameters = held.parameters();

    for (0..parameters.count()) |_| {
        const parameter = parameters.next() orelse return false;
        const name = parameter.name orelse continue;
        if (!is_comptime_parameter(context, parameter)) continue;
        if (std.mem.eql(u8, context.front_text(name), text)) return true;
    }

    return false;
}

fn is_comptime_parameter(context: *const Context, parameter: Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    const name = parameter.name orelse return false;

    if (parameter.type_span) |span| {
        assert(span.end() <= context.source.len);

        if (std.mem.eql(u8, scan.trim_ascii(context.span_text(span)), type_word)) return true;
    }

    if (name == 0) return false;
    return std.mem.eql(u8, context.front_text(name - 1), comptime_word);
}

fn runs_only_at_compile_time(context: *const Context, function: *const Function) bool {
    const tokens = context.tokens;
    const span = context.view(function.node).span();
    const name = function.name.text(context.source);
    const first = context.lexer_index_from(span.offset);

    assert(name.len > 0);
    assert(first < tokens.len);

    if (context.front.language != .zig) return false;
    if (scan.word_in(&exporting_words, context.text(tokens[first]))) return false;

    if (context.significant_before(first)) |before| {
        if (scan.word_in(&exporting_words, context.text(tokens[before]))) return false;
    }

    var outside: u32 = 0;

    for (context.token_index.identifiers()) |index| {
        const token = tokens[index];
        if (span.contains(token.offset)) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (!called_at_compile_time(context, index)) return false;

        outside += 1;
    }

    return outside > 0;
}

fn called_at_compile_time(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    const start = context.pairs.receiver_start(index);

    assert(start <= index);

    const found = context.view_at(.call, context.tokens[start].offset) orelse return false;
    const call = found.as_call() orelse return false;
    const named = call.name_token() orelse return false;
    if (context.front_token(named).offset != offset) return false;

    var ancestors = found.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return true;

        switch (held.category()) {
            .file, .@"struct" => return true,
            .function, .lambda => return held.signature_covers(offset),
            .declaration => {
                const spelled = held.type_of() orelse continue;
                if (spelled.span().contains(offset)) return true;
            },
            else => {},
        }

        if (held == .zig) {
            switch (held.zig.kind()) {
                .@"comptime", .array_type => return true,
                else => {},
            }
        }
    }

    return false;
}

fn delegates_to_a_namesake(
    context: *const Context,
    extra: *const ExtraGraph,
    function: *const Function,
    position: u32,
) bool {
    assert(position < context.tables.functions().len);

    if (context.front.language != .rust) return false;
    if (extra.cross_file.has(position)) return false;

    for (context.tables.edges_of(function)) |edge| {
        if (edge.target != position) return false;
    }

    for (extra.slice()) |edge| {
        if (edge.source != position) continue;
        if (edge.target != position) return false;
    }

    const view = context.view(function.node);
    const held = view.as_function() orelse return false;
    const body = held.body() orelse return false;
    const first = context.lexer_index_from(view.span().offset);
    if (first >= context.tokens.len) return false;
    if (!support.implements_a_trait(context, first)) return false;

    var children = body.children();
    var statement: ?View = null;

    for (0..children.count()) |_| {
        const child = children.next() orelse break;
        if (child.category() == .attribute) continue;

        statement = child;
        break;
    }

    const statement_first = statement orelse return false;
    const name = context.span_text(function.name);

    assert(name.len > 0);

    return evaluates_the_namesake(context, statement_first, name);
}

fn evaluates_the_namesake(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    switch (statement.category()) {
        .branch, .loop, .match => return false,
        else => {},
    }

    var calls = support.calls_within(context, statement.span());

    for (0..calls.remaining) |_| {
        const found = calls.next() orelse return false;
        const call = found.as_call() orelse continue;
        const named = call.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(named), name)) continue;

        const first = context.lexer_index_from(statement.span().offset);
        const last = context.lexer_index_from(found.span().offset);

        for (context.tokens[first..last]) |token| {
            if (token.is_keyword(.lambda)) return false;
            if (token.is_keyword(.@"return")) return false;
            if (token.is_punctuation(.ampersand_double)) return false;
            if (token.is_punctuation(.bar_double)) return false;
            if (token.is_punctuation(.bang)) return false;
            if (!token.is_punctuation(.other)) continue;
            if (std.mem.eql(u8, context.text(token), try_mark)) return false;
        }

        if (found.index() == statement.index()) return true;

        var ancestors = found.ancestors();

        for (0..ancestors.remaining + 1) |_| {
            const held = ancestors.next() orelse return false;
            if (held.index() == statement.index()) return true;

            switch (held.category()) {
                .branch, .condition, .except, .function, .lambda, .loop, .match => return false,
                else => {},
            }
        }

        return false;
    }

    return false;
}

fn reaches_no_namesake(
    context: *const Context,
    extra: *const ExtraGraph,
    function: *const Function,
    position: u32,
) bool {
    const functions = context.tables.functions();

    assert(position < functions.len);
    assert(extra.edge_count <= extra_edge_count_max);

    if (context.front.language != .rust) {
        if (context.front.language != .zig) return false;
    }

    if (extra.cross_file.has(position)) return false;

    const view = context.view(function.node);
    const held = view.as_function() orelse return false;
    var saw_self = false;

    for (context.tables.edges_of(function)) |edge| {
        if (!edge_blocks_self(context, extra, .{
            .edge = edge,
            .held = held,
            .position = position,
            .saw_self = &saw_self,
            .view = view,
        })) return false;
    }

    for (extra.slice()) |edge| {
        if (edge.source != position) continue;

        if (!edge_blocks_self(context, extra, .{
            .edge = .{ .call = edge.call, .source = edge.source, .target = edge.target },
            .held = held,
            .position = position,
            .saw_self = &saw_self,
            .view = view,
        })) return false;
    }

    return saw_self;
}

fn edge_blocks_self(
    context: *const Context,
    extra: *const ExtraGraph,
    options: struct {
        edge: scylla.Calls.Edge,
        held: Callable,
        position: u32,
        saw_self: *bool,
        view: View,
    },
) bool {
    const functions = context.tables.functions();

    assert(options.edge.target < functions.len);
    assert(options.position < functions.len);

    if (options.edge.target != options.position) {
        if (extra.is_recursive(&functions[options.edge.target], options.edge.target)) return false;
        if (context.front.language == .rust) return false;
        return true;
    }

    const call = call_of_edge(context, options.edge.call) orelse return false;
    const named = call.name_token() orelse return false;
    const name = context.lexer_index_at(context.front_token(named).offset) orelse return false;
    const method = call.receiver() != null;

    assert(name < context.tokens.len);

    const blocked: bool = blk: {
        if (context.front.language == .zig) {
            break :blk zig_arity_differs(context, options.held, call, name, method);
        }

        if (method) {
            if (options.held.receiver() == null) break :blk true;
        }

        if (arity_differs(context, options.held, call, name, method)) break :blk true;
        if (method) break :blk false;
        break :blk qualifies_by_a_type_parameter(context, options.view, name);
    };

    if (!blocked) return false;

    options.saw_self.* = true;

    return true;
}

fn call_of_edge(context: *const Context, span: Span) ?Call {
    assert(span.end() <= context.source.len);

    var calls = support.calls_within(context, span);

    for (0..calls.remaining) |_| {
        const found = calls.next() orelse return null;
        const held = found.span();
        if (held.offset != span.offset) continue;
        if (held.length != span.length) continue;
        return found.as_call();
    }

    return null;
}

fn zig_arity_differs(
    context: *const Context,
    held: Callable,
    call: Call,
    name: u32,
    method: bool,
) bool {
    assert(held.view.span().end() <= context.source.len);
    assert(call.view.span().end() <= context.source.len);
    assert(name < context.tokens.len);

    if (name + 1 >= context.tokens.len) return false;
    if (!context.tokens[name + 1].is_punctuation(.paren_open)) return false;

    const spelled = context.text(context.tokens[name]);
    if (spelled.len == 0) return false;
    if (spelled[0] == '@') return false;

    var parameters = held.parameters();
    var arguments = call.arguments();
    const parameter_count = parameters.count();
    const argument_count = arguments.count();

    assert(parameter_count <= parameter_count_max);

    if (argument_count == parameter_count) return false;
    if (method) {
        if (argument_count + 1 == parameter_count) return false;
    }

    return true;
}

fn arity_differs(
    context: *const Context,
    held: Callable,
    call: Call,
    name: u32,
    method: bool,
) bool {
    assert(held.view.span().end() <= context.source.len);
    assert(call.view.span().end() <= context.source.len);
    assert(name < context.tokens.len);

    if (name + 1 >= context.tokens.len) return false;
    if (!context.tokens[name + 1].is_punctuation(.paren_open)) return false;

    var parameters = held.parameters();
    var arguments = call.arguments();
    const receiver_count: u32 = @intFromBool(method);
    const parameter_count = parameters.count();
    const argument_count = arguments.count();

    assert(parameter_count <= parameter_count_max);

    return argument_count + receiver_count != parameter_count;
}

fn qualifies_by_a_type_parameter(context: *const Context, view: View, name: u32) bool {
    assert(context.front.language == .rust);
    assert(view.span().end() <= context.source.len);

    const tokens = context.tokens;

    assert(name < tokens.len);

    if (name < 2) return false;
    if (!context.is_path_separator(tokens[name - 1])) return false;
    if (tokens[name - 2].kind != .identifier) return false;

    if (name >= 3) {
        if (context.is_path_separator(tokens[name - 3])) return false;
    }

    const qualifier = context.text(tokens[name - 2]);

    return no_recursion_rust.is_a_parameter(context, view.rust, qualifier);
}

fn anchor_of(
    context: *const Context,
    extra: *const ExtraGraph,
    tables: EdgeTables,
    function: *const Function,
    position: u32,
) ?u32 {
    assert(extra.is_recursive(function, position));
    assert(position < context.tables.functions().len);
    if (extra.base_filtered) assert(tables != .none);

    var best: ?u32 = null;

    for (context.tables.edges_of(function)) |edge| {
        if (edge.target != position) continue;

        if (extra.base_filtered) {
            if (!base_edge_valid(context, tables, edge)) continue;
        }

        const anchor = edge_anchor(context, edge.call) orelse break;
        const earlier = best == null or anchor < best.?;
        if (earlier) best = anchor;
        break;
    }

    for (extra.slice()) |edge| {
        if (edge.source != position) continue;
        if (edge.target != position) continue;

        const anchor = edge_anchor(context, edge.call) orelse continue;
        const earlier = best == null or anchor < best.?;
        if (earlier) best = anchor;
    }

    if (best) |anchor| return anchor;

    const offset = if (no_recursion_javascript.is_script(context.front.language))
        no_recursion_javascript.declaration_offset_of(context, function)
    else
        context.view(function.node).span().offset;

    const declared = context.lexer_index_at(offset) orelse return null;
    const line = stream.line_start_of_token(context.tokens, context.source, declared);

    assert(line <= declared);

    return line;
}

fn edge_anchor(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const index = context.lexer_index_at(span.offset) orelse return null;
    if (context.tokens[index].kind == .string) return null;

    const start = context.pairs.receiver_start(index);

    assert(start <= index);

    return start;
}

pub fn base_edge_valid(
    context: *const Context,
    tables: EdgeTables,
    edge: scylla.Calls.Edge,
) bool {
    assert(edge.call.end() <= context.source.len);
    assert(edge.target < context.tables.functions().len);

    return switch (tables) {
        .none => true,
        .python => |python| python_base_edge_valid(context, python, edge),
        .rust => |declared| rust_base_edge_valid(context, declared, edge),
    };
}

fn rust_base_edge_valid(
    context: *const Context,
    declared: *RustMethods,
    edge: scylla.Calls.Edge,
) bool {
    assert(context.front.language == .rust);
    assert(edge.target < context.tables.functions().len);

    const method = context.view(context.tables.functions()[edge.target].node).rust;
    if (!no_recursion_rust.implements_a_trait(method)) return true;

    const call = call_of_edge(context, edge.call) orelse return true;
    return no_recursion_rust.reaches(declared, &.{ .call = call.view.rust, .method = method });
}

fn python_base_edge_valid(
    context: *const Context,
    tables: *const PythonTables,
    edge: scylla.Calls.Edge,
) bool {
    assert(context.front.language == .python);
    assert(edge.call.end() <= context.source.len);
    assert(edge.target < context.tables.functions().len);

    const found = call_of_edge(context, edge.call) orelse return true;
    const call = found.view.python.as_call() orelse return true;
    const callee = callbacks.unwrap_expression(call.callee() orelse return true);

    if (callee.kind() == .attribute) {
        return python_base_attribute_edge_valid(context, tables, callee, edge.target);
    }

    if (callee.kind() != .name_node) return true;

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return true,
    };

    var work: [python_callable_work_max]PythonCallableWork = undefined;
    var count: u32 = 1;

    work[0] = .{ .expression = callee, .hop = 0 };

    for (0..python_callable_work_max * 2) |_| {
        if (count == 0) return false;

        count -= 1;

        const item = work[count];
        const current = callbacks.unwrap_expression(item.expression);
        if (current.kind() != .name_node) return true;

        const candidates = no_recursion_python.declaration_candidates(context, semantic, current);

        for (candidates.slice()) |node| {
            const declaration = context.view(node).python;

            switch (python_base_edge_step(context, edge.target, declaration)) {
                .matched => return true,
                .rejected => {},
                .follow => |next| {
                    if (item.hop >= alias_hop_max) return true;

                    if (count < python_callable_work_max) {
                        work[count] = .{ .expression = next, .hop = item.hop + 1 };
                        count += 1;
                    }
                },
            }
        }
    }

    return true;
}

fn python_base_attribute_edge_valid(
    context: *const Context,
    tables: *const PythonTables,
    callee: PythonView,
    target: u32,
) bool {
    assert(callee.kind() == .attribute);
    assert(target < context.tables.functions().len);

    const receiver = callee.child_first() orelse return true;
    if (python_receiver_is_collection_literal(context, receiver)) return false;

    const target_fn = &context.tables.functions()[target];
    if (target_fn.container_node == null) return true;
    if (tables.overflowed) return true;

    const position = callbacks.attribute_name(callee) orelse return true;
    const method_name = callee.token_at(position).text(context.source);

    if (std.mem.eql(u8, method_name, "__class__")) return true;

    switch (python_narrow_classes(context, tables, receiver)) {
        .found => |set| if (set.count > 1) {
            for (set.classes[0..set.count]) |class_index| {
                if (python_class_dispatches_to(tables, &.{
                    .class_index = class_index,
                    .dynamic = true,
                    .is_super = false,
                    .name = method_name,
                    .target = target,
                })) return true;
            }

            return false;
        },
        .none, .stop => {},
    }

    const receiver_type = python_expression_infer(context, tables, receiver) orelse return false;
    if (receiver_type.coroutine) return false;
    if (receiver_type.class_index >= tables.class_count) return false;

    const is_super = receiver_type.kind == .super_object;

    const dynamic = switch (receiver_type.kind) {
        .instance => true,
        .class_object => receiver_type.dynamic,
        .super_object => false,
        else => return false,
    };

    return python_class_dispatches_to(tables, &.{
        .class_index = receiver_type.class_index,
        .dynamic = dynamic,
        .is_super = is_super,
        .name = method_name,
        .target = target,
    });
}

fn python_receiver_is_collection_literal(context: *const Context, raw_receiver: PythonView) bool {
    assert(context.front.language == .python);
    assert(raw_receiver.index() < raw_receiver.tree.count());

    var current = raw_receiver;

    for (0..alias_hop_max + 1) |_| {
        current = callbacks.unwrap_expression(current);

        switch (current.kind()) {
            .dict, .dict_comp, .generator_exp, .list, .list_comp, .set, .set_comp, .tuple => {
                return true;
            },
            .call => {
                const call = current.as_call() orelse return false;
                const callee = callbacks.unwrap_expression(call.callee() orelse return false);
                if (callee.kind() != .name_node) return false;
                if (!python_name_is_unshadowed(context, callee, false)) return false;

                const name = callee.text(context.source);
                return scan.word_in(&python_passthrough_calls, name) or
                    std.mem.eql(u8, name, "dict");
            },
            .name_node => {
                const declaration = no_recursion_python.selected_declaration(
                    context,
                    current,
                ) orelse
                    return false;
                if (declaration.kind() != .name_node) return false;

                current = no_recursion_python.binding_assigned_value(
                    declaration,
                ) orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn python_class_dispatches_to(
    tables: *const PythonTables,
    options: *const struct {
        class_index: u16,
        dynamic: bool,
        is_super: bool,
        name: []const u8,
        target: u32,
    },
) bool {
    assert(options.class_index < tables.class_count);
    assert(options.name.len <= tables.source.len);

    if (python_method_lookup(tables, &.{
        .class_index = options.class_index,
        .include_self = !options.is_super,
        .kind = null,
        .name = options.name,
    })) |method| {
        if (method.row == options.target) return true;
    }

    if (!options.dynamic) return false;

    var descendants: [python_class_count_max]u16 = undefined;
    const count = python_class_related(tables, options.class_index, false, &descendants);

    for (descendants[0..count]) |sub_index| {
        const override = python_method_lookup_direct(
            tables,
            sub_index,
            options.name,
            method_kind_any,
        ) orelse continue;

        if (override.row == options.target) return true;
    }

    return false;
}

fn python_base_edge_step(
    context: *const Context,
    target: u32,
    declaration: PythonView,
) PythonEdgeMatch {
    assert(context.front.language == .python);
    assert(target < context.tables.functions().len);
    assert(declaration.index() < declaration.tree.count());

    switch (declaration.kind()) {
        .async_function_def, .function_def, .lambda => {
            const row = function_row_of_node(context, declaration.index()) orelse return .rejected;
            return if (row == target) .matched else .rejected;
        },
        .arg => return .rejected,
        .name_node => {
            const value = no_recursion_python.binding_assigned_value(declaration) orelse
                return .matched;
            const unwrapped = callbacks.unwrap_expression(value);

            if (unwrapped.kind() == .lambda) {
                const row = function_row_of_node(context, unwrapped.index()) orelse
                    return .rejected;
                return if (row == target) .matched else .rejected;
            }

            if (unwrapped.kind() != .name_node) return .matched;
            return .{ .follow = unwrapped };
        },
        else => return .matched,
    }
}

pub fn function_row_of_node(context: *const Context, node: u32) ?u32 {
    const functions = context.tables.functions();

    assert(node < context.front.node_count());
    assert(functions.len <= std.math.maxInt(u32));

    const found = context.tables.function_at(node) orelse return null;
    const base = @intFromPtr(functions.ptr);
    const item = @intFromPtr(found);

    assert(item >= base);

    const row: u32 = @intCast(@divExact(item - base, @sizeOf(Function)));

    assert(row < functions.len);
    assert(&functions[row] == found);

    return row;
}

pub fn is_reassigned(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const declared = bindings.at(binding).name.offset;
    var references = bindings.references_of(binding);

    for (0..references.remaining) |_| {
        const reference = references.next() orelse return false;
        if (reference.name.offset == declared) continue;
        if (reference.is_store) return true;
        if (is_addressed(context, reference.name)) return true;
    }

    return false;
}

fn is_addressed(context: *const Context, name: Span) bool {
    assert(name.length > 0);
    assert(name.end() <= context.source.len);

    var index = context.lexer_index_from(name.offset);

    for (0..address_level_max) |_| {
        index = context.significant_before(index) orelse return false;

        const token = context.tokens[index];
        if (token.is_punctuation(.paren_open)) continue;
        return std.mem.eql(u8, context.text(token), address_operator);
    }

    return true;
}

pub fn owner_function_row(context: *const Context, node: View) ?u32 {
    assert(node.index() < context.front.node_count());

    const origin = node.span().offset;
    var current = node.boundary_above();

    assert(origin <= context.source.len);

    for (0..frame_depth_max) |_| {
        const held = current orelse return null;

        if (function_row_of_node(context, held.index())) |row| {
            const covered = switch (held) {
                .python => |inner| if (inner.kind() == .lambda)
                    (inner.children().last() orelse return null).span().contains(origin)
                else
                    (inner.child_first_of(.block) orelse return null).span().contains(origin),
                .zig => |inner| (inner.child_first_of(.block) orelse return null).span().contains(
                    origin,
                ),
                else => true,
            };

            return if (covered) row else null;
        }

        current = held.boundary_above();
    }

    return null;
}

fn after_last_dot(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, text, '.') orelse return text;

    assert(dot < text.len);

    return text[dot + 1 ..];
}

fn python_edges_collect(
    context: *const Context,
    tables: *PythonTables,
    extra: *ExtraGraph,
) void {
    assert(context.front.language == .python);
    assert(extra.edge_count == 0);

    if (context.tables.functions().len == 0) return;

    for (context.front.nodes_of(.@"struct")) |node| {
        python_class_register(context, tables, context.view(node).python);
    }

    for (0..tables.class_count) |index| {
        python_class_bases_record(context, tables, @intCast(index));
    }

    for (0..tables.class_count) |index| {
        python_class_members_scan(context, tables, @intCast(index));
    }

    python_class_aliases_scan(context, tables);

    if (tables.class_count > 0) {
        for (context.front.nodes_of(.declaration)) |node| {
            python_self_field_record(context, tables, context.view(node).python);
        }
    }

    for (context.front.nodes_of(.call)) |node| {
        const call_view = context.view(node).python;
        const caller = owner_function_row(context, context.view(node)) orelse continue;
        const call = call_view.as_call() orelse continue;
        const callee = call.callee() orelse continue;
        const site: PythonCallSite = .{ .call = call_view.span(), .caller = caller };

        python_callable_edges_push(context, tables, extra, site, callee);

        if (callbacks.callback_of(context, call, callee)) |callback| {
            python_callable_edges_push(context, tables, extra, site, callback);
        }
    }

    if (!tables.has_properties) return;

    for (context.front.nodes_of(.call)) |node| {
        const call_view = context.view(node).python;
        const caller = owner_function_row(context, context.view(node)) orelse continue;
        const target = python_getattr_target(context, call_view) orelse continue;

        python_getattr_property_visit(
            context,
            tables,
            extra,
            .{ .call = call_view.span(), .caller = caller },
            target,
        );
    }

    for (context.front.nodes_of(.expression)) |node| {
        const view = context.view(node).python;
        if (view.kind() != .attribute) continue;

        python_attribute_visit(context, tables, extra, view);
    }
}

fn python_class_bases_record(
    context: *const Context,
    tables: *PythonTables,
    class_index: u16,
) void {
    assert(class_index < tables.class_count);
    assert(context.front.language == .python);

    const class_view = context.view(tables.classes[class_index].node).python;
    const class_def = class_view.as_class() orelse return;
    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const raw = bases.next() orelse break;
        const base_expression = if (raw.kind() == .subscript)
            raw.child_first() orelse continue
        else
            raw;

        const base_index = python_class_of_expression(
            context,
            tables,
            base_expression,
            python_class_none,
        ) orelse continue;

        if (base_index == class_index) continue;

        const class_item = &tables.classes[class_index];
        if (std.mem.findScalar(u16, class_item.bases[0..class_item.base_count], base_index) !=
            null) continue;
        if (class_item.base_count >= python_base_count_max) continue;

        class_item.bases[class_item.base_count] = base_index;
        class_item.base_count += 1;
    }
}

fn python_class_aliases_scan(context: *const Context, tables: *PythonTables) void {
    assert(context.front.language == .python);
    assert(tables.class_count <= python_class_count_max);

    const flow = if (context.front.tables.python.flow) |*held| held else return;
    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return,
    };

    for (semantic.binding_slice(), 0..) |held, index| {
        const is_repeated = held.name_previous < index;
        if (is_repeated) continue;

        const scope = semantic.scope_at(held.scope);
        if (scope.kind != .class) continue;

        const class_index = python_class_index_of_node(tables, scope.node) orelse continue;
        var sites: [python_alias_site_max]u32 = undefined;

        for (flow.sites_at_exit(@intCast(index), &sites)) |site| {
            const target = context.view(flow.sites.get(site).node).python;
            if (target.kind() != .name_node) continue;

            python_class_alias_register(context, tables, class_index, target);
        }
    }
}

fn python_class_alias_register(
    context: *const Context,
    tables: *PythonTables,
    class_index: u16,
    target: PythonView,
) void {
    assert(class_index < tables.class_count);
    assert(target.kind() == .name_node);

    const flow = &context.front.tables.python.flow.?;
    const assignments = flow.assignments_of(target.index());

    for (assignments) |assignment| {
        const value = context.view(assignment.value).python;

        python_class_alias_push(context, tables, class_index, .{
            .target = target,
            .value = value,
        });
    }

    if (assignments.len > 0) return;

    const value = no_recursion_python.binding_assigned_value(target) orelse return;

    python_class_alias_push(context, tables, class_index, .{ .target = target, .value = value });
}

fn python_class_alias_push(
    context: *const Context,
    tables: *PythonTables,
    class_index: u16,
    alias: struct { target: PythonView, value: PythonView },
) void {
    assert(alias.target.node != alias.value.node);
    assert(class_index < tables.class_count);
    assert(tables.method_count <= python_method_count_max);

    var aliased = python_class_alias_value(context, tables, class_index, alias.value) orelse
        return;

    if (tables.method_count >= python_method_count_max) {
        tables.overflowed = true;

        return;
    }

    aliased.class_index = class_index;
    aliased.name = alias.target.span();
    tables.methods[tables.method_count] = aliased;
    tables.method_count += 1;
}

fn python_class_alias_value(
    context: *const Context,
    tables: *const PythonTables,
    class_index: u16,
    value: PythonView,
) ?PythonMethod {
    assert(class_index < tables.class_count);
    assert(value.span().end() <= context.source.len);

    const unwrapped = python_alias_followed(context, value);

    if (unwrapped.kind() == .name_node) {
        return python_function_method_of_name(context, tables, class_index, unwrapped);
    }

    if (unwrapped.kind() == .attribute) {
        const receiver = unwrapped.child_first() orelse return null;
        const attribute_position = callbacks.attribute_name(unwrapped) orelse return null;
        const attribute_name = unwrapped.token_at(attribute_position).text(context.source);
        const owner = python_class_of_expression(context, tables, receiver, class_index) orelse
            return null;

        return python_method_lookup(tables, &.{
            .class_index = owner,
            .include_self = true,
            .kind = null,
            .name = attribute_name,
        });
    }

    if (unwrapped.kind() == .lambda) {
        const row = function_row_of_node(context, unwrapped.index()) orelse return null;

        return .{
            .class_index = class_index,
            .kind = .method,
            .name = unwrapped.span(),
            .returns = null,
            .row = row,
        };
    }

    return null;
}

fn python_alias_followed(context: *const Context, start: PythonView) PythonView {
    assert(context.front.language == .python);
    assert(start.index() < start.tree.count());

    var current = callbacks.unwrap_expression(start);

    for (0..alias_hop_max) |_| {
        if (current.kind() != .name_node) return current;

        const declaration = no_recursion_python.selected_declaration(context, current) orelse
            return current;
        if (declaration.kind() != .name_node) return current;

        const value = no_recursion_python.binding_assigned_value(declaration) orelse return current;

        current = callbacks.unwrap_expression(value);
    }

    return current;
}

fn python_function_method_of_name(
    context: *const Context,
    tables: *const PythonTables,
    class_index: u16,
    name_view: PythonView,
) ?PythonMethod {
    assert(class_index < tables.class_count);
    assert(name_view.kind() == .name_node);

    const declaration = no_recursion_python.selected_declaration(context, name_view) orelse
        return null;

    switch (declaration.kind()) {
        .async_function_def, .function_def => {
            const row = function_row_of_node(context, declaration.index()) orelse return null;

            for (tables.methods[0..tables.method_count]) |method| {
                if (method.row == row) return method;
            }

            const function_def = declaration.as_function() orelse return null;
            const enclosing = python_enclosing_class_index(tables, declaration);

            const returns: ?PythonType = if (function_def.returns_annotation()) |annotation|
                python_type_parse(tables, annotation.text(context.source), enclosing)
            else
                null;

            return .{
                .class_index = class_index,
                .is_async = declaration.kind() == .async_function_def,
                .kind = .method,
                .name = name_view.span(),
                .returns = returns,
                .row = row,
            };
        },
        else => return null,
    }
}

fn python_class_register(
    context: *const Context,
    tables: *PythonTables,
    class_view: PythonView,
) void {
    assert(context.front.language == .python);
    assert(tables.class_count <= python_class_count_max);
    assert(class_view.kind() == .class_def);

    if (tables.class_count >= python_class_count_max) {
        tables.overflowed = true;
        return;
    }

    const class_def = class_view.as_class() orelse return;
    const name_position = class_def.name_token() orelse return;
    const body = class_def.body() orelse return;
    const enclosing_class = python_enclosing_class_index(tables, class_view);
    const dataclass = python_class_is_dataclass(context, class_def);
    var bases = class_def.bases();
    var django_model = false;

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const tail = after_last_dot(scan.trim_ascii(base.text(context.source)));

        if (std.mem.endsWith(u8, tail, "Model")) {
            django_model = true;
            break;
        }
    }

    tables.classes[tables.class_count] = .{
        .body_node = body.index(),
        .dataclass = dataclass,
        .django_model = django_model,
        .enclosing_class = enclosing_class,
        .name = class_view.token_at(name_position).span(),
        .node = class_view.index(),
    };

    tables.class_count += 1;
}

fn python_class_is_dataclass(context: *const Context, class_def: scylla.python.ClassDef) bool {
    assert(context.front.language == .python);
    assert(class_def.view.kind() == .class_def);

    var decorators = class_def.decorators();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        const expression = callbacks.unwrap_expression(decorator.child_first() orelse continue);

        if (expression.kind() == .call) {
            const call = expression.as_call() orelse continue;
            const callee = callbacks.unwrap_expression(call.callee() orelse continue);
            if (!callbacks.names_dataclass(context, callee)) continue;

            if (callbacks.keyword_value(context, call, "init")) |init_argument| {
                const unwrapped = callbacks.unwrap_expression(init_argument);
                const constant = unwrapped.as_constant() orelse return true;
                if (constant.literal_class() != .boolean) return true;
                if (std.mem.eql(u8, unwrapped.text(context.source), "False")) return false;
            }

            return true;
        }

        if (callbacks.names_dataclass(context, expression)) return true;
    }

    return false;
}

fn python_class_members_scan(
    context: *const Context,
    tables: *PythonTables,
    class_index: u16,
) void {
    assert(class_index < tables.class_count);
    assert(context.front.language == .python);

    const body = context.view(tables.classes[class_index].body_node).python;
    var children = body.children();
    var pending_kind: PythonMethodKind = .method;
    var pending_setter_name: ?Span = null;
    var pending_skip = false;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .decorator => python_decorator_pending_apply(
                context,
                child,
                &.{
                    .kind = &pending_kind,
                    .setter_name = &pending_setter_name,
                    .skip = &pending_skip,
                },
            ),
            .async_function_def, .function_def => {
                if (!pending_skip) {
                    python_method_register(context, tables, .{
                        .class_index = class_index,
                        .function_view = child,
                        .kind = pending_kind,
                        .setter_name = pending_setter_name,
                    });
                }

                pending_kind = .method;
                pending_setter_name = null;
                pending_skip = false;
            },
            .ann_assign => {
                python_class_field_record(context, tables, class_index, child);
                pending_kind = .method;
                pending_setter_name = null;
                pending_skip = false;
            },
            .assign => {
                python_django_field_record(context, tables, class_index, child);
                pending_kind = .method;
                pending_setter_name = null;
                pending_skip = false;
            },
            else => {
                pending_kind = .method;
                pending_setter_name = null;
                pending_skip = false;
            },
        }
    }
}

fn python_decorator_pending_apply(
    context: *const Context,
    decorator: PythonView,
    pending: *const struct {
        kind: *PythonMethodKind,
        setter_name: *?Span,
        skip: *bool,
    },
) void {
    assert(decorator.kind() == .decorator);
    assert(context.front.language == .python);

    const classified = python_decorator_classify(context, decorator);

    switch (classified.kind) {
        .class_method => pending.kind.* = .class_method,
        .other => {},
        .property_deleter => {
            pending.kind.* = .property_deleter;
            pending.setter_name.* = classified.target_name;
        },
        .property_getter => pending.kind.* = .property_getter,
        .property_setter => {
            pending.kind.* = .property_setter;
            pending.setter_name.* = classified.target_name;
        },
        .skip => pending.skip.* = true,
        .static_method => pending.kind.* = .static_method,
    }
}

fn python_method_register(
    context: *const Context,
    tables: *PythonTables,
    options: struct {
        class_index: u16,
        function_view: PythonView,
        kind: PythonMethodKind,
        setter_name: ?Span,
    },
) void {
    assert(options.class_index < tables.class_count);
    assert(tables.method_count <= python_method_count_max);

    if (tables.method_count >= python_method_count_max) {
        tables.overflowed = true;
        return;
    }

    const function_def = options.function_view.as_function() orelse return;
    const name_position = function_def.name_token() orelse return;
    const row = function_row_of_node(context, options.function_view.index()) orelse return;
    const default_name = options.function_view.token_at(name_position).span();
    const name = options.setter_name orelse default_name;

    var returns: ?PythonType = if (function_def.returns_annotation()) |annotation|
        python_type_parse(tables, annotation.text(context.source), options.class_index)
    else
        null;

    if (returns == null) {
        if (function_def.returns_annotation() == null) {
            if (context.tables.functions()[row].returned_node) |returned| {
                if (python_class_index_of_node(tables, returned)) |returned_class| {
                    returns = .{ .class_index = returned_class, .kind = .instance };
                }
            }
        }
    }

    switch (options.kind) {
        .property_deleter, .property_getter, .property_setter => tables.has_properties = true,
        else => {},
    }

    tables.methods[tables.method_count] = .{
        .class_index = options.class_index,
        .is_async = options.function_view.kind() == .async_function_def,
        .kind = options.kind,
        .name = name,
        .returns = returns,
        .row = row,
    };

    tables.method_count += 1;
}

fn python_decorator_classify(context: *const Context, decorator: PythonView) PythonDecorator {
    assert(decorator.kind() == .decorator);
    assert(context.front.language == .python);

    const expression = decorator.child_first() orelse return .{ .kind = .other };

    if (expression.kind() == .name_node) {
        const name = expression.text(context.source);
        if (std.mem.eql(u8, name, "property")) return .{ .kind = .property_getter };
        if (std.mem.eql(u8, name, "cached_property")) return .{ .kind = .property_getter };
        if (std.mem.eql(u8, name, "classmethod")) return .{ .kind = .class_method };
        if (std.mem.eql(u8, name, "staticmethod")) return .{ .kind = .static_method };
        if (std.mem.eql(u8, name, "overload")) return .{ .kind = .skip };
        return .{ .kind = .other };
    }

    if (expression.kind() != .attribute) return .{ .kind = .other };

    const attribute_position = callbacks.attribute_name(expression) orelse
        return .{ .kind = .other };
    const attribute_name = expression.token_at(attribute_position).text(context.source);
    if (std.mem.eql(u8, attribute_name, "cached_property")) return .{ .kind = .property_getter };
    if (std.mem.eql(u8, attribute_name, "overload")) return .{ .kind = .skip };

    const is_deleter = std.mem.eql(u8, attribute_name, "deleter");

    if (!is_deleter) {
        const is_setter = std.mem.eql(u8, attribute_name, "setter");
        if (!is_setter) return .{ .kind = .other };
    }

    const receiver = expression.child_first() orelse return .{ .kind = .other };
    if (receiver.kind() != .name_node) return .{ .kind = .other };

    return .{
        .kind = if (is_deleter) .property_deleter else .property_setter,
        .target_name = receiver.span(),
    };
}

fn python_class_field_record(
    context: *const Context,
    tables: *PythonTables,
    class_index: u16,
    assign_view: PythonView,
) void {
    assert(class_index < tables.class_count);
    assert(assign_view.kind() == .ann_assign);

    const assign = assign_view.as_assign() orelse return;
    const target = assign_view.child_first() orelse return;
    if (target.kind() != .name_node) return;

    if (assign.annotation()) |annotation| {
        if (python_type_parse(tables, annotation.text(context.source), class_index)) |field_type| {
            python_field_push(tables, class_index, target.span(), field_type);

            return;
        }
    }

    python_django_field_record(context, tables, class_index, assign_view);
}

fn python_django_field_record(
    context: *const Context,
    tables: *PythonTables,
    class_index: u16,
    assign_view: PythonView,
) void {
    assert(class_index < tables.class_count);
    assert(assign_view.kind() == .assign or assign_view.kind() == .ann_assign);

    const assign = assign_view.as_assign() orelse return;
    var targets = assign.targets();
    const target = targets.next() orelse return;
    if (target.kind() != .name_node) return;

    const value = assign.value() orelse return;
    if (value.kind() != .call) return;

    const call = value.as_call() orelse return;
    const callee = call.callee() orelse return;

    const field_kind: []const u8 = switch (callee.kind()) {
        .name_node => callee.text(context.source),
        .attribute => blk: {
            const position = callbacks.attribute_name(callee) orelse return;
            break :blk callee.token_at(position).text(context.source);
        },
        else => return,
    };

    const is_many = std.mem.eql(u8, field_kind, "ManyToManyField");
    const is_one_to_one = std.mem.eql(u8, field_kind, "OneToOneField");

    if (!is_many) {
        if (!is_one_to_one) {
            if (!std.mem.eql(u8, field_kind, "ForeignKey")) return;
        }
    }

    tables.classes[class_index].django_model = true;

    const target_argument = callbacks.positional_argument(call, 0) orelse
        callbacks.keyword_value(context, call, "to") orelse return;
    const target_class = python_django_target_class(
        context,
        tables,
        class_index,
        target_argument,
    ) orelse return;

    const forward_type: PythonType = .{
        .class_index = target_class,
        .kind = if (is_many) .queryset else .instance,
    };

    python_field_push(tables, class_index, target.span(), forward_type);

    python_django_reverse_record(context, tables, .{
        .call = call,
        .is_one_to_one = is_one_to_one,
        .owner_class = class_index,
        .target_class = target_class,
    });
}

fn python_django_target_class(
    context: *const Context,
    tables: *const PythonTables,
    class_index: u16,
    argument: PythonView,
) ?u16 {
    assert(class_index < tables.class_count);
    assert(argument.span().end() <= context.source.len);

    if (argument.as_constant()) |constant| {
        if (constant.literal_class() != .text) return null;

        const content = scan.trim_ascii(constant.content_span(context.source).text(context.source));
        if (content.len == 0) return null;
        if (std.mem.eql(u8, content, "self")) return class_index;

        const model_name = after_last_dot(content);
        if (python_class_lookup(tables, model_name, class_index)) |found| {
            return found;
        }

        if (model_name.len == 0) return null;

        for (tables.classes[0..tables.class_count], 0..) |class_item, index| {
            if (std.ascii.eqlIgnoreCase(class_item.name.text(context.source), model_name)) {
                const found: u16 = @intCast(index);

                assert(found < tables.class_count);

                return found;
            }
        }

        return null;
    }

    if (argument.kind() == .name_node) {
        const name = argument.text(context.source);
        return python_class_lookup(tables, name, class_index);
    }

    if (argument.kind() == .attribute) {
        const position = callbacks.attribute_name(argument) orelse return null;
        const name = argument.token_at(position).text(context.source);
        return python_class_lookup(tables, name, class_index);
    }

    return null;
}

fn python_django_reverse_record(
    context: *const Context,
    tables: *PythonTables,
    options: struct {
        call: scylla.python.Call,
        is_one_to_one: bool,
        owner_class: u16,
        target_class: u16,
    },
) void {
    assert(options.owner_class < tables.class_count);
    assert(options.target_class < tables.class_count);

    if (callbacks.keyword_value(context, options.call, "related_name")) |related| {
        const constant = related.as_constant() orelse return;
        if (constant.literal_class() == .text) {
            const name_span = constant.content_span(context.source);
            const text = name_span.text(context.source);
            if (text.len == 0) return;
            if (text[text.len - 1] == '+') return;

            const reverse_type: PythonType = .{
                .class_index = options.owner_class,
                .kind = if (options.is_one_to_one) .instance else .queryset,
            };

            python_field_push(tables, options.target_class, name_span, reverse_type);

            return;
        }

        if (constant.literal_class() != .none) return;
    }

    if (tables.reverse_count >= python_reverse_count_max) return;

    tables.reverses[tables.reverse_count] = .{
        .one_to_one = options.is_one_to_one,
        .owner_class = options.owner_class,
        .target_class = options.target_class,
    };

    tables.reverse_count += 1;
}

fn python_self_field_record(
    context: *const Context,
    tables: *PythonTables,
    declaration: PythonView,
) void {
    assert(context.front.language == .python);
    assert(tables.class_count <= python_class_count_max);
    assert(declaration.index() < declaration.tree.count());

    switch (declaration.kind()) {
        .ann_assign, .assign => {},
        else => return,
    }

    const owner = python_enclosing_method_class(tables, declaration) orelse return;
    const arguments = owner.function.child_first_of(.arguments) orelse return;
    const argument_first = arguments.child_first_of(.arg) orelse return;
    const argument = argument_first.as_argument() orelse return;
    const parameter_position = argument.name_token() orelse return;
    const parameter_name = argument_first.token_at(parameter_position).text(context.source);
    if (python_method_is_non_instance(context, tables, owner.class_index, owner.function)) return;

    const assign = declaration.as_assign() orelse return;

    if (declaration.kind() == .ann_assign) {
        python_self_ann_assign_record(context, tables, &.{
            .assign = assign,
            .declaration = declaration,
            .owner_class = owner.class_index,
            .self_name = parameter_name,
        });

        return;
    }

    const value = assign.value() orelse return;
    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        const target = targets.next() orelse break;

        python_self_target_record(context, tables, &.{
            .owner_class = owner.class_index,
            .self_name = parameter_name,
            .target = target,
            .value = value,
        });
    }
}

fn python_self_ann_assign_record(
    context: *const Context,
    tables: *PythonTables,
    options: *const struct {
        assign: scylla.python.Assign,
        declaration: PythonView,
        owner_class: u16,
        self_name: []const u8,
    },
) void {
    assert(options.declaration.kind() == .ann_assign);
    assert(options.owner_class < tables.class_count);

    const target = options.declaration.child_first() orelse return;
    const attribute_span = python_self_attribute_span(
        context,
        target,
        options.self_name,
    ) orelse return;
    const attribute_name = attribute_span.text(context.source);
    if (python_field_lookup_direct(tables, options.owner_class, attribute_name) != null) return;

    if (options.assign.annotation()) |annotation| {
        const parsed = python_type_parse(
            tables,
            annotation.text(context.source),
            options.owner_class,
        );

        if (parsed) |field_type| {
            python_field_push(tables, options.owner_class, attribute_span, field_type);

            return;
        }
    }

    const value = options.assign.value() orelse return;
    const inferred = python_expression_infer(context, tables, value) orelse return;

    python_field_push(tables, options.owner_class, attribute_span, inferred);
}

fn python_self_attribute_span(
    context: *const Context,
    target: PythonView,
    self_name: []const u8,
) ?Span {
    assert(context.front.language == .python);
    assert(self_name.len > 0);
    assert(target.span().end() <= context.source.len);

    const unwrapped = callbacks.unwrap_parentheses(target);
    if (unwrapped.kind() != .attribute) return null;

    const receiver = unwrapped.child_first() orelse return null;
    if (receiver.kind() != .name_node) return null;
    if (!std.mem.eql(u8, receiver.text(context.source), self_name)) return null;

    const position = callbacks.attribute_name(unwrapped) orelse return null;

    return unwrapped.token_at(position).span();
}

fn python_self_target_record(
    context: *const Context,
    tables: *PythonTables,
    options: *const struct {
        owner_class: u16,
        self_name: []const u8,
        target: PythonView,
        value: PythonView,
    },
) void {
    assert(options.owner_class < tables.class_count);
    assert(options.self_name.len > 0);

    var work: [python_narrow_work_max]PythonTargetValue = undefined;
    var count: u32 = 1;
    var cursor: u32 = 0;

    work[0] = .{ .slot = null, .target = options.target, .value = options.value };

    for (0..python_narrow_work_max) |_| {
        if (cursor >= count) break;

        const item = work[cursor];
        cursor += 1;

        const target = callbacks.unwrap_parentheses(item.target);
        const value = callbacks.unwrap_expression(item.value);

        if (python_self_attribute_span(context, target, options.self_name)) |span| {
            if (python_field_lookup_direct(
                tables,
                options.owner_class,
                span.text(context.source),
            ) != null) continue;

            const inferred = python_expression_infer_slot(context, tables, value, item.slot) orelse
                continue;

            python_field_push(tables, options.owner_class, span, inferred);

            continue;
        }

        if (item.slot != null) continue;

        if (target.kind() != .list) {
            if (target.kind() != .tuple) continue;
        }

        python_self_unpack_targets(&.{ .target = target, .value = value }, &work, &count);
    }
}

fn python_self_unpack_targets(
    options: *const struct { target: PythonView, value: PythonView },
    work: *[python_narrow_work_max]PythonTargetValue,
    count: *u32,
) void {
    assert(options.target.kind() == .list or options.target.kind() == .tuple);
    assert(options.value.index() < options.value.node_count());
    assert(count.* <= python_narrow_work_max);

    const is_display = options.value.kind() == .list or options.value.kind() == .tuple;
    var children = options.target.children();

    for (0..python_narrow_work_max) |_| {
        const child = children.next() orelse break;
        if (count.* == python_narrow_work_max) break;

        const slot = no_recursion_python.unpack_slot_of(options.target, child.index()) orelse break;
        const is_element = is_display and !slot.is_starred;

        const element = if (is_element)
            no_recursion_python.unpack_element(options.value, slot)
        else
            null;

        work[count.*] = .{
            .slot = if (element == null) slot else null,
            .target = if (slot.is_starred) child.child_first() orelse break else child,
            .value = element orelse options.value,
        };

        count.* += 1;
    }
}

fn python_enclosing_method_class(tables: *const PythonTables, node: PythonView) ?PythonMethodOwner {
    assert(tables.class_count <= python_class_count_max);
    assert(node.index() < node.tree.count());

    var current = node.parent();

    for (0..frame_depth_max) |_| {
        const held = current orelse return null;

        switch (held.kind()) {
            .async_function_def, .function_def => {
                const block = held.parent() orelse return null;
                if (block.kind() != .block) return null;

                const class_node = block.parent() orelse return null;
                if (class_node.kind() != .class_def) return null;

                const index = python_class_index_of_node(tables, class_node.index()) orelse
                    return null;
                return .{ .class_index = index, .function = held };
            },
            .class_def, .lambda, .module => return null,
            else => current = held.parent(),
        }
    }

    return null;
}

fn python_enclosing_class_index(tables: *const PythonTables, node: PythonView) u16 {
    assert(tables.class_count <= python_class_count_max);
    assert(node.index() < node.tree.count());

    var current = node.parent();

    for (0..frame_depth_max) |_| {
        const held = current orelse return python_class_none;

        if (held.kind() == .class_def) {
            for (tables.classes[0..tables.class_count], 0..) |item, index| {
                if (item.node == held.index()) return @intCast(index);
            }

            return python_class_none;
        }

        current = held.parent();
    }

    return python_class_none;
}

fn python_method_is_non_instance(
    context: *const Context,
    tables: *const PythonTables,
    class_index: u16,
    function_view: PythonView,
) bool {
    assert(class_index < tables.class_count);
    assert(context.front.language == .python);
    assert(function_view.index() < function_view.tree.count());

    const row = function_row_of_node(context, function_view.index()) orelse return false;

    for (tables.methods[0..tables.method_count]) |method| {
        if (method.class_index != class_index) continue;
        if (method.row != row) continue;
        return method.kind == .class_method or method.kind == .static_method;
    }

    return false;
}

fn python_field_push(
    tables: *PythonTables,
    class_index: u16,
    name: Span,
    field_type: PythonType,
) void {
    assert(class_index < tables.class_count);
    assert(name.end() <= tables.source.len);

    if (tables.field_count >= python_field_count_max) {
        tables.overflowed = true;
        return;
    }

    if (python_field_lookup_direct(tables, class_index, name.text(tables.source)) != null) return;

    tables.fields[tables.field_count] = .{
        .class_index = class_index,
        .field_type = field_type,
        .name = name,
    };

    tables.field_count += 1;
}

fn python_class_related(
    tables: *const PythonTables,
    class_index: u16,
    upward: bool,
    out: *[python_class_count_max]u16,
) u32 {
    assert(class_index < tables.class_count);
    assert(tables.class_count <= python_class_count_max);

    var visited: [python_class_count_max]bool = @splat(false);
    var queue: [python_class_count_max]u16 = undefined;
    var queue_count: u32 = 1;
    var out_count: u32 = 0;

    visited[class_index] = true;
    queue[0] = class_index;

    for (0..python_class_count_max) |cursor| {
        if (cursor >= queue_count) break;

        const node_index = queue[cursor];
        const current = tables.classes[node_index];

        for (tables.classes[0..tables.class_count], 0..) |candidate, position| {
            if (visited[position]) continue;

            const target: u16 = @intCast(position);

            const linked = if (upward)
                std.mem.findScalar(u16, current.bases[0..current.base_count], target) != null
            else
                std.mem.findScalar(u16, candidate.bases[0..candidate.base_count], node_index) !=
                    null;

            if (!linked) continue;

            visited[position] = true;
            out[out_count] = target;
            out_count += 1;

            if (queue_count < python_class_count_max) {
                queue[queue_count] = target;
                queue_count += 1;
            }
        }
    }

    assert(out_count <= python_class_count_max);

    return out_count;
}

fn python_field_lookup_direct(
    tables: *const PythonTables,
    class_index: u16,
    name: []const u8,
) ?PythonType {
    assert(class_index < tables.class_count);
    assert(name.len <= tables.source.len);

    for (tables.fields[0..tables.field_count]) |field| {
        if (field.class_index != class_index) continue;
        if (std.mem.eql(u8, field.name.text(tables.source), name)) return field.field_type;
    }

    return null;
}

fn python_field_lookup(
    tables: *const PythonTables,
    class_index: u16,
    name: []const u8,
    include_self: bool,
) ?PythonType {
    assert(class_index < tables.class_count);
    assert(name.len <= tables.source.len);

    if (include_self) {
        if (python_field_lookup_direct(tables, class_index, name)) |found| return found;
    }

    var ancestors: [python_class_count_max]u16 = undefined;
    const count = python_class_related(tables, class_index, true, &ancestors);

    for (ancestors[0..count]) |base_index| {
        if (python_field_lookup_direct(tables, base_index, name)) |found| return found;
    }

    return null;
}

fn python_method_lookup_direct(
    tables: *const PythonTables,
    class_index: u16,
    name: []const u8,
    kind: ?PythonMethodKind,
) ?PythonMethod {
    assert(class_index < tables.class_count);
    assert(name.len <= tables.source.len);

    var found: ?PythonMethod = null;

    for (tables.methods[0..tables.method_count]) |method| {
        if (method.class_index != class_index) continue;

        if (kind) |wanted| {
            if (method.kind != wanted) continue;
        } else {
            switch (method.kind) {
                .property_deleter, .property_getter, .property_setter => continue,
                else => {},
            }
        }

        if (std.mem.eql(u8, method.name.text(tables.source), name)) found = method;
    }

    return found;
}

fn python_method_lookup(
    tables: *const PythonTables,
    options: *const struct {
        class_index: u16,
        include_self: bool,
        kind: ?PythonMethodKind,
        name: []const u8,
    },
) ?PythonMethod {
    assert(options.class_index < tables.class_count);
    assert(options.name.len <= tables.source.len);

    if (options.include_self) {
        if (python_method_lookup_direct(
            tables,
            options.class_index,
            options.name,
            options.kind,
        )) |found| {
            return found;
        }
    }

    var ancestors: [python_class_count_max]u16 = undefined;
    const count = python_class_related(tables, options.class_index, true, &ancestors);

    for (ancestors[0..count]) |base_index| {
        if (python_method_lookup_direct(tables, base_index, options.name, options.kind)) |found| {
            return found;
        }
    }

    return null;
}

fn python_class_index_of_node(tables: *const PythonTables, node: u32) ?u16 {
    assert(tables.class_count <= python_class_count_max);
    assert(node < std.math.maxInt(u32));

    for (tables.classes[0..tables.class_count], 0..) |item, index| {
        if (item.node == node) return @intCast(index);
    }

    return null;
}

fn python_class_of_expression(
    context: *const Context,
    tables: *const PythonTables,
    expression: PythonView,
    enclosing_class: u16,
) ?u16 {
    assert(context.front.language == .python);
    assert(expression.span().end() <= context.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    const unwrapped = callbacks.unwrap_expression(expression);

    if (unwrapped.kind() == .name_node) {
        if (no_recursion_python.selected_declaration(context, unwrapped)) |declaration| {
            if (declaration.kind() == .class_def) {
                return python_class_index_of_node(tables, declaration.index());
            }

            if (declaration.kind() == .alias) return null;
        }

        return python_class_lookup(tables, unwrapped.text(context.source), enclosing_class);
    }

    if (unwrapped.kind() != .attribute) return null;

    var segments: [type_peel_max]Span = undefined;
    var count: u32 = 0;
    var current = unwrapped;

    for (0..type_peel_max) |_| {
        if (current.kind() != .attribute) break;
        if (count >= type_peel_max) return null;

        const position = callbacks.attribute_name(current) orelse return null;

        segments[count] = current.token_at(position).span();
        count += 1;
        current = callbacks.unwrap_expression(current.child_first() orelse return null);
    }

    if (current.kind() != .name_node) return null;

    var class_index = python_class_of_expression_name(
        context,
        tables,
        current,
        enclosing_class,
    ) orelse return null;

    for (0..count) |step| {
        const segment = segments[count - 1 - step].text(context.source);

        class_index = python_nested_class_lookup(tables, class_index, segment) orelse return null;
    }

    return class_index;
}

fn python_class_of_expression_name(
    context: *const Context,
    tables: *const PythonTables,
    name_node: PythonView,
    enclosing_class: u16,
) ?u16 {
    assert(name_node.kind() == .name_node);
    assert(context.front.language == .python);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    if (no_recursion_python.selected_declaration(context, name_node)) |declaration| {
        if (declaration.kind() == .class_def) {
            return python_class_index_of_node(tables, declaration.index());
        }

        if (declaration.kind() == .alias) return null;
    }

    return python_class_lookup(tables, name_node.text(context.source), enclosing_class);
}

fn python_nested_class_lookup(
    tables: *const PythonTables,
    parent_class: u16,
    name: []const u8,
) ?u16 {
    assert(parent_class < tables.class_count);
    assert(name.len <= tables.source.len);

    for (tables.classes[0..tables.class_count], 0..) |class_item, index| {
        if (class_item.enclosing_class != parent_class) continue;
        if (std.mem.eql(u8, class_item.name.text(tables.source), name)) return @intCast(index);
    }

    return null;
}

fn python_class_lookup(tables: *const PythonTables, name: []const u8, enclosing_class: u16) ?u16 {
    assert(tables.class_count <= python_class_count_max);
    assert(name.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    if (name.len == 0) return null;

    const tail = after_last_dot(name);

    if (std.mem.eql(u8, tail, "Self")) {
        if (enclosing_class < tables.class_count) return enclosing_class;
        return null;
    }

    if (std.mem.findScalar(u8, name, '.') == null) {
        if (enclosing_class < tables.class_count) {
            if (python_nested_class_lookup(tables, enclosing_class, name)) |nested| return nested;
        }

        for (tables.classes[0..tables.class_count], 0..) |class_item, index| {
            if (std.mem.eql(u8, class_item.name.text(tables.source), name)) {
                return @intCast(index);
            }
        }

        return null;
    }

    var segments = std.mem.splitScalar(u8, name, '.');
    const head = scan.trim_ascii(segments.next() orelse return null);
    if (head.len == 0) return null;

    var current = python_class_lookup_unqualified(tables, head, enclosing_class) orelse return null;

    for (0..type_peel_max) |_| {
        const segment = scan.trim_ascii(segments.next() orelse return current);
        if (segment.len == 0) return null;

        current = python_nested_class_lookup(tables, current, segment) orelse return null;
    }

    return null;
}

fn python_class_lookup_unqualified(
    tables: *const PythonTables,
    name: []const u8,
    enclosing_class: u16,
) ?u16 {
    assert(tables.class_count <= python_class_count_max);
    assert(name.len > 0);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    if (enclosing_class < tables.class_count) {
        if (python_nested_class_lookup(tables, enclosing_class, name)) |nested| return nested;
    }

    for (tables.classes[0..tables.class_count], 0..) |class_item, index| {
        if (std.mem.eql(u8, class_item.name.text(tables.source), name)) return @intCast(index);
    }

    return null;
}

fn python_attribute_visit(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    attribute_view: PythonView,
) void {
    assert(attribute_view.kind() == .attribute);
    assert(context.front.language == .python);

    const caller = owner_function_row(context, context.view(attribute_view.index())) orelse return;
    const access = python_attribute_access(attribute_view);
    if (access == .ignore) return;

    const receiver = attribute_view.child_first() orelse return;
    const name_position = callbacks.attribute_name(attribute_view) orelse return;
    const name = attribute_view.token_at(name_position).text(context.source);
    const site: PythonCallSite = .{ .call = attribute_view.span(), .caller = caller };

    switch (python_narrow_classes(context, tables, receiver)) {
        .found => |set| if (set.count > 1) {
            for (set.classes[0..set.count]) |class_index| {
                python_property_edges_push(context, tables, extra, site, &.{
                    .access = access,
                    .class_index = class_index,
                    .dynamic = true,
                    .is_super = false,
                    .name = name,
                });
            }

            return;
        },
        .none, .stop => {},
    }

    const receiver_type = python_expression_infer(context, tables, receiver) orelse return;
    if (receiver_type.coroutine) return;
    if (receiver_type.class_index >= tables.class_count) return;

    const is_super = switch (receiver_type.kind) {
        .instance => false,
        .super_object => true,
        else => return,
    };

    python_property_edges_push(context, tables, extra, site, &.{
        .access = access,
        .class_index = receiver_type.class_index,
        .dynamic = !is_super,
        .is_super = is_super,
        .name = name,
    });
}

fn python_property_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    options: *const struct {
        access: AttributeAccess,
        class_index: u16,
        dynamic: bool,
        is_super: bool,
        name: []const u8,
    },
) void {
    assert(options.class_index < tables.class_count);
    assert(site.call.end() <= context.source.len);

    const kinds = [_]PythonMethodKind{ .property_deleter, .property_getter, .property_setter };

    for (kinds) |kind| {
        const active = switch (kind) {
            .property_deleter => options.access == .delete,
            .property_getter => options.access == .read or options.access == .read_write,
            .property_setter => options.access == .write or options.access == .read_write,
            else => false,
        };
        if (!active) continue;

        python_method_edges_push(context, tables, extra, site, &.{
            .class_index = options.class_index,
            .dynamic = options.dynamic,
            .is_super = options.is_super,
            .kind = kind,
            .name = options.name,
        });
    }
}

fn python_attribute_access(attribute: PythonView) AttributeAccess {
    assert(attribute.kind() == .attribute);
    assert(attribute.index() < attribute.tree.count());

    var child = attribute;

    for (0..type_peel_max) |_| {
        const parent = child.parent() orelse return .read;

        switch (parent.kind()) {
            .list, .parenthesized, .starred, .tuple => child = parent,
            .delete => return .delete,
            .assign => {
                const value = parent.children().last() orelse return .read;
                return if (value.index() == child.index()) .read else .write;
            },
            .ann_assign => {
                const first = parent.child_first() orelse return .read;
                if (first.index() != child.index()) return .read;

                const assign = parent.as_assign() orelse return .ignore;
                return if (assign.value() == null) .ignore else .write;
            },
            .aug_assign => {
                const first = parent.child_first() orelse return .read;
                return if (first.index() == child.index()) .read_write else .read;
            },
            .async_for, .comprehension, .@"for" => {
                const first = parent.child_first() orelse return .read;
                return if (first.index() == child.index()) .write else .read;
            },
            .with_item => {
                const first = parent.child_first() orelse return .read;
                return if (first.index() == child.index()) .read else .write;
            },
            else => return .read,
        }
    }

    return .read;
}

fn python_name_is_unshadowed(
    context: *const Context,
    name_node: PythonView,
    allow_import: bool,
) bool {
    assert(name_node.kind() == .name_node);
    assert(context.front.language == .python);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(name_node.span()) orelse return true;
    const reference = bindings.reference_at(reference_index);
    const binding = bindings.at(reference.resolution.bound);

    return allow_import and binding.class == .import;
}

fn python_callable_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    expression: PythonView,
) void {
    assert(context.front.language == .python);
    assert(site.call.end() <= context.source.len);
    assert(expression.span().end() <= context.source.len);

    var work: [python_callable_work_max]PythonCallableWork = undefined;
    var count: u32 = 1;

    work[0] = .{ .expression = expression, .hop = 0 };

    for (0..python_callable_work_max * 2) |_| {
        if (count == 0) return;

        count -= 1;

        const item = work[count];
        const current = callbacks.unwrap_expression(item.expression);

        if (current.kind() == .lambda) {
            if (function_row_of_node(context, current.index())) |row| {
                extra.push(context, .{ .call = site.call, .source = site.caller, .target = row });
            }

            continue;
        }

        if (current.kind() == .attribute) {
            python_attribute_call_edges_push(context, tables, extra, site, current);

            continue;
        }

        if (current.kind() == .call) {
            if (python_callable_call_edges_push(context, tables, extra, site, &.{
                .call_view = current,
                .count = &count,
                .hop = item.hop,
                .work = &work,
            })) continue;
        }

        if (current.kind() != .name_node) {
            python_dynamic_constructor_edges_push(context, tables, extra, site, current);

            continue;
        }

        python_name_call_edges_push(context, tables, extra, site, &.{
            .count = &count,
            .hop = item.hop,
            .name_view = current,
            .work = &work,
        });
    }
}

fn python_callable_call_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    options: *const struct {
        call_view: PythonView,
        count: *u32,
        hop: u8,
        work: *[python_callable_work_max]PythonCallableWork,
    },
) bool {
    assert(options.call_view.kind() == .call);
    assert(site.call.end() <= context.source.len);

    if (python_partial_target(context, options.call_view)) |wrapped| {
        if (options.hop < alias_hop_max) {
            if (options.count.* < python_callable_work_max) {
                options.work[options.count.*] = .{ .expression = wrapped, .hop = options.hop + 1 };
                options.count.* += 1;
            }
        }

        return true;
    }

    if (python_getattr_target(context, options.call_view)) |target| {
        python_receiver_member_call_edges_push(
            context,
            tables,
            extra,
            site,
            target.receiver,
            target.name,
        );

        return true;
    }

    return false;
}

fn python_name_call_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    options: *const struct {
        count: *u32,
        hop: u8,
        name_view: PythonView,
        work: *[python_callable_work_max]PythonCallableWork,
    },
) void {
    assert(options.name_view.kind() == .name_node);
    assert(site.call.end() <= context.source.len);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return,
    };

    const candidates = no_recursion_python.declaration_candidates(
        context,
        semantic,
        options.name_view,
    );

    for (candidates.slice()) |node| {
        python_declaration_call_edges_push(context, tables, extra, site, &.{
            .count = options.count,
            .declaration = context.view(node).python,
            .hop = options.hop,
            .name_view = options.name_view,
            .work = options.work,
        });
    }
}

fn python_declaration_call_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    options: *const struct {
        count: *u32,
        declaration: PythonView,
        hop: u8,
        name_view: PythonView,
        work: *[python_callable_work_max]PythonCallableWork,
    },
) void {
    assert(options.name_view.kind() == .name_node);
    assert(site.call.end() <= context.source.len);

    switch (options.declaration.kind()) {
        .async_function_def, .function_def, .lambda => {
            if (function_row_of_node(context, options.declaration.index())) |row| {
                extra.push(context, .{ .call = site.call, .source = site.caller, .target = row });
            }
        },
        .class_def => {
            const class_index = python_class_index_of_node(
                tables,
                options.declaration.index(),
            ) orelse return;

            python_constructor_edges_push(context, tables, extra, site, class_index, false);
        },
        .arg => {
            const parameter_type = python_parameter_type(
                context,
                tables,
                options.declaration,
            ) orelse return;
            if (parameter_type.coroutine) return;
            if (parameter_type.kind != .class_object) return;
            if (parameter_type.class_index >= tables.class_count) return;

            python_constructor_edges_push(
                context,
                tables,
                extra,
                site,
                parameter_type.class_index,
                parameter_type.dynamic,
            );
        },
        .name_node => python_alias_call_edges_push(context, tables, extra, site, options.*),
        else => {},
    }
}

fn python_alias_call_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    options: anytype,
) void {
    assert(options.declaration.kind() == .name_node);
    assert(site.call.end() <= context.source.len);

    if (no_recursion_python.binding_assigned_value(options.declaration)) |value| {
        const unwrapped = callbacks.unwrap_expression(value);

        if (unwrapped.kind() == .lambda) {
            if (function_row_of_node(context, unwrapped.index())) |row| {
                extra.push(context, .{ .call = site.call, .source = site.caller, .target = row });
            }

            return;
        }

        if (options.hop < alias_hop_max) {
            if (options.count.* < python_callable_work_max) {
                options.work[options.count.*] = .{ .expression = value, .hop = options.hop + 1 };
                options.count.* += 1;
            }
        }

        return;
    }

    python_dynamic_constructor_edges_push(context, tables, extra, site, options.name_view);
}

fn python_attribute_call_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    attribute: PythonView,
) void {
    assert(attribute.kind() == .attribute);
    assert(site.call.end() <= context.source.len);

    const receiver = attribute.child_first() orelse return;
    const position = callbacks.attribute_name(attribute) orelse return;
    const name = attribute.token_at(position).text(context.source);

    if (std.mem.eql(u8, name, "__class__")) {
        python_dynamic_constructor_edges_push(context, tables, extra, site, attribute);

        return;
    }

    python_receiver_member_call_edges_push(context, tables, extra, site, receiver, name);
}

fn python_receiver_member_call_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    receiver: PythonView,
    name: []const u8,
) void {
    assert(context.front.language == .python);
    assert(site.call.end() <= context.source.len);
    assert(receiver.span().end() <= context.source.len);

    if (std.mem.eql(u8, name, "__class__")) {
        const inferred = python_expression_infer(context, tables, receiver) orelse return;
        if (inferred.coroutine) return;
        if (inferred.kind != .instance) return;
        if (inferred.class_index >= tables.class_count) return;

        python_constructor_edges_push(context, tables, extra, site, inferred.class_index, true);

        return;
    }

    switch (python_narrow_classes(context, tables, receiver)) {
        .found => |set| if (set.count > 1) {
            for (set.classes[0..set.count]) |class_index| {
                python_method_edges_push(context, tables, extra, site, &.{
                    .class_index = class_index,
                    .dynamic = true,
                    .is_super = false,
                    .name = name,
                });
            }

            return;
        },
        .none, .stop => {},
    }

    const receiver_type = python_expression_infer(context, tables, receiver) orelse return;
    if (receiver_type.coroutine) return;
    if (receiver_type.class_index >= tables.class_count) return;

    const is_super = receiver_type.kind == .super_object;

    const dynamic: bool = switch (receiver_type.kind) {
        .instance => true,
        .class_object => receiver_type.dynamic,
        .super_object => false,
        else => return,
    };

    python_method_edges_push(context, tables, extra, site, &.{
        .class_index = receiver_type.class_index,
        .dynamic = dynamic,
        .is_super = is_super,
        .name = name,
    });
}

fn python_getattr_property_visit(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    target: PythonGetattrTarget,
) void {
    assert(context.front.language == .python);
    assert(target.name.len > 0);
    assert(site.call.end() <= context.source.len);

    switch (python_narrow_classes(context, tables, target.receiver)) {
        .found => |set| if (set.count > 1) {
            for (set.classes[0..set.count]) |class_index| {
                python_property_edges_push(context, tables, extra, site, &.{
                    .access = .read,
                    .class_index = class_index,
                    .dynamic = true,
                    .is_super = false,
                    .name = target.name,
                });
            }

            return;
        },
        .none, .stop => {},
    }

    const receiver_type = python_expression_infer(context, tables, target.receiver) orelse return;
    if (receiver_type.coroutine) return;
    if (receiver_type.class_index >= tables.class_count) return;

    const is_super = switch (receiver_type.kind) {
        .instance => false,
        .super_object => true,
        else => return,
    };

    python_property_edges_push(context, tables, extra, site, &.{
        .access = .read,
        .class_index = receiver_type.class_index,
        .dynamic = !is_super,
        .is_super = is_super,
        .name = target.name,
    });
}

fn python_partial_target(context: *const Context, call_view: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(call_view.kind() == .call);

    const call = call_view.as_call() orelse return null;
    const callee = callbacks.unwrap_parentheses(call.callee() orelse return null);
    if (!callbacks.names_partial(context, callee)) return null;

    return callbacks.positional_argument(call, 0);
}

fn python_getattr_target(context: *const Context, call_view: PythonView) ?PythonGetattrTarget {
    assert(context.front.language == .python);
    assert(call_view.kind() == .call);

    const call = call_view.as_call() orelse return null;
    const callee = callbacks.unwrap_parentheses(call.callee() orelse return null);
    if (!callbacks.names_getattr(context, callee)) return null;

    const receiver = callbacks.positional_argument(call, 0) orelse return null;
    const argument = callbacks.positional_argument(call, 1) orelse return null;
    const name_expression = callbacks.unwrap_parentheses(argument);
    const constant = name_expression.as_constant() orelse return null;
    if (constant.literal_class() != .text) return null;

    const name = constant.content_span(context.source).text(context.source);
    if (name.len == 0) return null;

    return .{ .name = name, .receiver = receiver };
}

fn python_dynamic_constructor_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    expression: PythonView,
) void {
    assert(context.front.language == .python);
    assert(site.call.end() <= context.source.len);
    assert(expression.index() < expression.tree.count());

    const inferred = python_expression_infer(context, tables, expression) orelse return;
    if (inferred.coroutine) return;
    if (inferred.kind != .class_object) return;
    if (inferred.class_index >= tables.class_count) return;

    const index = inferred.class_index;

    python_constructor_edges_push(context, tables, extra, site, index, inferred.dynamic);
}

fn python_constructor_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    class_index: u16,
    dynamic: bool,
) void {
    assert(class_index < tables.class_count);
    assert(site.call.end() <= context.source.len);

    for ([_][]const u8{ "__new__", "__init__" }) |name| {
        python_method_edges_push(context, tables, extra, site, &.{
            .class_index = class_index,
            .dynamic = dynamic,
            .is_super = false,
            .name = name,
        });
    }

    if (python_class_invokes_post_init(tables, class_index, dynamic)) {
        python_method_edges_push(context, tables, extra, site, &.{
            .class_index = class_index,
            .dynamic = dynamic,
            .is_super = false,
            .name = "__post_init__",
        });
    }
}

fn python_class_invokes_post_init(
    tables: *const PythonTables,
    class_index: u16,
    dynamic: bool,
) bool {
    assert(class_index < tables.class_count);
    assert(tables.class_count <= python_class_count_max);

    if (python_class_has_generated_init(tables, class_index)) return true;

    if (!dynamic) return false;

    var descendants: [python_class_count_max]u16 = undefined;
    const count = python_class_related(tables, class_index, false, &descendants);

    for (descendants[0..count]) |sub_index| {
        if (python_class_has_generated_init(tables, sub_index)) return true;
    }

    return false;
}

fn python_class_has_generated_init(tables: *const PythonTables, class_index: u16) bool {
    assert(class_index < tables.class_count);
    assert(tables.class_count <= python_class_count_max);

    const own = python_method_lookup_direct(tables, class_index, "__init__", method_kind_any);
    if (own != null) return false;
    if (tables.classes[class_index].dataclass) return true;

    var ancestors: [python_class_count_max]u16 = undefined;
    const count = python_class_related(tables, class_index, true, &ancestors);

    for (ancestors[0..count]) |base_index| {
        const inherited = python_method_lookup_direct(
            tables,
            base_index,
            "__init__",
            method_kind_any,
        );

        if (inherited != null) {
            return false;
        }

        if (tables.classes[base_index].dataclass) return true;
    }

    return false;
}

fn python_method_edges_push(
    context: *const Context,
    tables: *const PythonTables,
    extra: *ExtraGraph,
    site: PythonCallSite,
    options: *const struct {
        class_index: u16,
        dynamic: bool,
        is_super: bool,
        kind: ?PythonMethodKind = null,
        name: []const u8,
    },
) void {
    assert(options.class_index < tables.class_count);
    assert(options.name.len <= context.source.len);
    assert(site.call.end() <= context.source.len);

    const primary = python_method_lookup(tables, &.{
        .class_index = options.class_index,
        .include_self = !options.is_super,
        .kind = options.kind,
        .name = options.name,
    });

    if (primary) |method| {
        extra.push(context, .{ .call = site.call, .source = site.caller, .target = method.row });
    }

    if (!options.dynamic) return;

    var descendants: [python_class_count_max]u16 = undefined;
    const count = python_class_related(tables, options.class_index, false, &descendants);

    for (descendants[0..count]) |sub_index| {
        const override = python_method_lookup_direct(
            tables,
            sub_index,
            options.name,
            options.kind,
        ) orelse continue;

        extra.push(context, .{ .call = site.call, .source = site.caller, .target = override.row });
    }
}

fn python_narrow_classes(
    context: *const Context,
    tables: *const PythonTables,
    expression: PythonView,
) PythonNarrowOutcome {
    assert(context.front.language == .python);
    assert(expression.index() < expression.tree.count());

    const target = callbacks.unwrap_parentheses(expression);

    switch (target.kind()) {
        .attribute, .name_node => {},
        else => return .none,
    }

    var child = expression;

    for (0..frame_depth_max) |_| {
        const parent = child.parent() orelse break;
        const step: PythonNarrowStep = .{ .child = child, .parent = parent, .target = target };

        const outcome: PythonNarrowOutcome = switch (parent.kind()) {
            .bool_op => python_bool_op_narrowing(context, tables, &step),
            .@"if", .if_exp => python_if_narrowing(context, tables, &step),
            .match_case => python_match_case_narrowing(context, tables, &step),
            .dict_comp, .generator_exp, .list_comp, .set_comp => python_comp_narrowing(
                context,
                tables,
                &step,
            ),
            .block => python_block_narrowing(context, tables, &step),
            else => .none,
        };

        switch (outcome) {
            .found => |set| return .{ .found = set },
            .stop => return .stop,
            .none => {},
        }

        switch (parent.kind()) {
            .async_function_def, .class_def, .function_def, .lambda, .module => break,
            else => {},
        }

        child = parent;
    }

    if (target.kind() != .name_node) return .none;

    const declaration = no_recursion_python.selected_declaration(context, target) orelse
        return .none;
    if (declaration.kind() != .match_as) return .none;

    const inner = declaration.child_first() orelse return .none;
    var set: PythonClassSet = .{};

    python_narrow_classes_extract(context, tables, inner, true, &set);

    return if (set.count > 0) .{ .found = set } else .none;
}

fn python_bool_op_narrowing(
    context: *const Context,
    tables: *const PythonTables,
    step: *const PythonNarrowStep,
) PythonNarrowOutcome {
    assert(step.parent.kind() == .bool_op);
    assert(step.parent.index() < step.child.index());
    assert(step.target.index() < step.target.tree.count());

    const is_and = step.parent.token_first(.and_keyword) != null;

    if (!is_and) {
        if (step.parent.token_first(.or_keyword) == null) return .none;
    }

    var terms = step.parent.children();
    var set: PythonClassSet = .{};

    for (0..terms.remaining) |_| {
        const term = terms.next() orelse break;
        if (term.index() == step.child.index()) break;

        python_isinstance_cond(
            context,
            tables,
            &.{ .condition = term, .negated = !is_and, .target = step.target },
            &set,
        );

        if (set.count > 0) return .{ .found = set };
    }

    return .none;
}

fn python_if_narrowing(
    context: *const Context,
    tables: *const PythonTables,
    step: *const PythonNarrowStep,
) PythonNarrowOutcome {
    assert(step.parent.kind() == .@"if" or step.parent.kind() == .if_exp);
    assert(step.parent.index() < step.child.index());
    assert(step.target.index() < step.target.tree.count());

    var parts = step.parent.children();
    const first = parts.next() orelse return .none;
    const second = parts.next() orelse return .none;
    const is_exp = step.parent.kind() == .if_exp;
    const cond = if (is_exp) second else first;

    const negated: bool = if (is_exp) blk: {
        const else_arm = parts.next() orelse return .none;
        if (step.child.index() == first.index()) break :blk false;
        if (step.child.index() == else_arm.index()) break :blk true;
        return .none;
    } else blk: {
        if (step.child.index() == cond.index()) return .none;
        break :blk step.child.index() != second.index();
    };

    var set: PythonClassSet = .{};

    python_isinstance_cond(
        context,
        tables,
        &.{ .condition = cond, .negated = negated, .target = step.target },
        &set,
    );

    return if (set.count > 0) .{ .found = set } else .none;
}

fn python_match_case_narrowing(
    context: *const Context,
    tables: *const PythonTables,
    step: *const PythonNarrowStep,
) PythonNarrowOutcome {
    assert(step.parent.kind() == .match_case);
    assert(step.parent.index() < step.child.index());
    assert(step.target.index() < step.target.tree.count());

    const pattern = step.parent.child_first() orelse return .none;
    if (step.child.index() == pattern.index()) return .none;

    const match_view = step.parent.parent() orelse return .none;
    if (match_view.kind() != .match) return .none;

    const subject = match_view.child_first() orelse return .none;
    const left = callbacks.unwrap_parentheses(subject);

    if (!python_expression_matches_target(context, &.{ .left = left, .right = step.target })) {
        return .none;
    }

    var set: PythonClassSet = .{};

    python_narrow_classes_extract(context, tables, pattern, true, &set);

    return if (set.count > 0) .{ .found = set } else .none;
}

fn python_comp_narrowing(
    context: *const Context,
    tables: *const PythonTables,
    step: *const PythonNarrowStep,
) PythonNarrowOutcome {
    assert(step.parent.index() < step.child.index());
    assert(step.target.index() < step.target.tree.count());

    if (step.child.kind() == .comprehension) return .none;

    var clauses = step.parent.children_of(.comprehension);
    var set: PythonClassSet = .{};

    for (0..clauses.remaining) |_| {
        const clause = clauses.next() orelse break;
        var parts = clause.children();

        _ = parts.next() orelse continue;
        _ = parts.next() orelse continue;

        for (0..parts.remaining) |_| {
            const filter = parts.next() orelse break;

            python_isinstance_cond(
                context,
                tables,
                &.{ .condition = filter, .negated = false, .target = step.target },
                &set,
            );

            if (set.count > 0) return .{ .found = set };
        }
    }

    return .none;
}

fn python_block_narrowing(
    context: *const Context,
    tables: *const PythonTables,
    step: *const PythonNarrowStep,
) PythonNarrowOutcome {
    assert(step.parent.kind() == .block);
    assert(step.parent.index() < step.child.index());
    assert(step.target.index() < step.target.tree.count());

    if (!tables.mentions.prepare(context)) return python_block_walk(context, tables, step);

    const mentioned = tables.mentions.between(&.{
        .first = step.parent.index() + 1,
        .stop = step.child.index(),
        .text = step.target.text(context.source),
    });
    var seen: ?u32 = null;

    for (0..mentioned.len) |back| {
        const node = context.view(mentioned[mentioned.len - 1 - back].node).python;

        const statement = python_statement_in(&.{
            .block = step.parent,
            .node = node,
        }) orelse continue;

        if (seen == statement.index()) continue;

        seen = statement.index();

        switch (python_statement_narrowing(context, tables, &.{
            .statement = statement,
            .target = step.target,
        })) {
            .none => {},
            .found => |set| return .{ .found = set },
            .stop => return .stop,
        }
    }

    return .none;
}

fn python_block_walk(
    context: *const Context,
    tables: *const PythonTables,
    step: *const PythonNarrowStep,
) PythonNarrowOutcome {
    assert(step.parent.kind() == .block);
    assert(step.parent.index() < step.child.index());

    var children = step.parent.children();
    var outcome: PythonNarrowOutcome = .none;

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;
        if (statement.index() == step.child.index()) break;

        switch (python_statement_narrowing(context, tables, &.{
            .statement = statement,
            .target = step.target,
        })) {
            .none => {},
            .found => |set| outcome = .{ .found = set },
            .stop => outcome = .stop,
        }
    }

    return outcome;
}

fn python_statement_in(options: *const struct { block: PythonView, node: PythonView }) ?PythonView {
    assert(options.block.kind() == .block);
    assert(options.block.index() < options.node.index());

    var current = options.node;

    for (0..frame_depth_max) |_| {
        const parent = current.parent() orelse return null;
        if (parent.index() == options.block.index()) return current;

        current = parent;
    }

    return null;
}

fn python_statement_narrowing(
    context: *const Context,
    tables: *const PythonTables,
    options: *const struct { statement: PythonView, target: PythonView },
) PythonNarrowOutcome {
    assert(context.front.language == .python);
    assert(options.statement.index() < options.target.index());

    if (python_statement_assigns_target(
        context,
        &.{ .statement = options.statement, .target = options.target },
    )) return .stop;

    const is_if = switch (options.statement.kind()) {
        .assert => false,
        .@"if" => true,
        else => return .none,
    };
    var parts = options.statement.children();
    const cond = parts.next() orelse return .none;

    if (is_if) {
        const body = parts.next() orelse return .none;
        const last = body.children().last() orelse return .none;

        switch (last.kind()) {
            .@"break", .@"continue", .raise, .@"return" => {},
            else => return .none,
        }
    }

    var found: PythonClassSet = .{};

    python_isinstance_cond(
        context,
        tables,
        &.{ .condition = cond, .negated = is_if, .target = options.target },
        &found,
    );

    return if (found.count > 0) .{ .found = found } else .none;
}

fn python_isinstance_cond(
    context: *const Context,
    tables: *const PythonTables,
    options: *const struct { condition: PythonView, negated: bool, target: PythonView },
    out: *PythonClassSet,
) void {
    assert(context.front.language == .python);
    assert(options.condition.index() < options.condition.tree.count());
    assert(options.target.index() < options.target.tree.count());

    const held = callbacks.unwrap_parentheses(options.condition);

    python_isinstance_call(
        context,
        tables,
        &.{ .expression = held, .negated = options.negated, .target = options.target },
        out,
    );

    if (out.count > 0) return;
    if (held.kind() != .bool_op) return;
    if (held.token_first(if (options.negated) .or_keyword else .and_keyword) == null) return;

    var terms = held.children();

    for (0..terms.remaining) |_| {
        const term = callbacks.unwrap_parentheses(terms.next() orelse break);

        python_isinstance_call(
            context,
            tables,
            &.{ .expression = term, .negated = options.negated, .target = options.target },
            out,
        );

        if (out.count > 0) return;
    }
}

fn python_isinstance_call(
    context: *const Context,
    tables: *const PythonTables,
    options: *const struct { expression: PythonView, negated: bool, target: PythonView },
    out: *PythonClassSet,
) void {
    assert(context.front.language == .python);
    assert(options.expression.index() < options.expression.tree.count());
    assert(options.target.index() < options.target.tree.count());

    var expression = options.expression;

    if (options.negated) {
        if (expression.kind() != .unary_op) return;
        if (expression.token_first(.not_keyword) == null) return;

        expression = callbacks.unwrap_parentheses(expression.child_first() orelse return);
    }

    if (expression.kind() != .call) return;

    const left = no_recursion_mentions.isinstance_subject(context, expression) orelse return;
    const call = expression.as_call().?;
    if (!python_name_is_unshadowed(context, call.callee().?, false)) return;

    const class_argument = callbacks.positional_argument(call, 1) orelse return;
    if (callbacks.positional_argument(call, 2) != null) return;

    if (!python_expression_matches_target(context, &.{ .left = left, .right = options.target })) {
        return;
    }

    python_narrow_classes_extract(context, tables, class_argument, false, out);
}

fn python_work_push_children(
    parent: PythonView,
    work: *[python_narrow_work_max]PythonView,
    count: *u32,
) void {
    assert(parent.index() < parent.tree.count());
    assert(count.* <= python_narrow_work_max);

    var children = parent.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (count.* >= python_narrow_work_max) break;

        work[count.*] = child;
        count.* += 1;
    }
}

fn python_narrow_classes_extract(
    context: *const Context,
    tables: *const PythonTables,
    root: PythonView,
    is_pattern: bool,
    out: *PythonClassSet,
) void {
    assert(context.front.language == .python);
    assert(root.index() < root.tree.count());

    const enclosing = python_enclosing_class_index(tables, root);
    var work: [python_narrow_work_max]PythonView = undefined;
    var count: u32 = 1;
    var index: u32 = 0;

    work[0] = root;

    for (0..python_narrow_work_max) |_| {
        if (index >= count) break;

        const raw = work[index];
        index += 1;

        if (is_pattern) {
            switch (raw.kind()) {
                .match_as => {
                    if (count < python_narrow_work_max) {
                        const inner = raw.child_first() orelse continue;

                        work[count] = inner;
                        count += 1;
                    }
                },
                .match_or => python_work_push_children(raw, &work, &count),
                .match_class => {
                    const class_node = raw.child_first() orelse continue;
                    if (python_class_of_expression(context, tables, class_node, enclosing)) |cls| {
                        out.push(cls);
                    }
                },
                else => {},
            }

            continue;
        }

        const item = callbacks.unwrap_parentheses(raw);

        const expand = switch (item.kind()) {
            .tuple => true,
            .bin_op => item.token_first(.bar) != null,
            else => false,
        };

        if (expand) {
            python_work_push_children(item, &work, &count);
        } else if (python_class_of_expression(context, tables, item, enclosing)) |cls| {
            out.push(cls);
        } else {}
    }
}

fn python_expression_matches_target(
    context: *const Context,
    options: *const struct { left: PythonView, right: PythonView },
) bool {
    assert(context.front.language == .python);
    assert(options.left.span().end() <= context.source.len);
    assert(options.right.span().end() <= context.source.len);

    const left_text = scan.trim_ascii(options.left.text(context.source));
    const right_text = scan.trim_ascii(options.right.text(context.source));
    if (!std.mem.eql(u8, left_text, right_text)) return false;

    if (options.left.kind() != .name_node) return true;
    if (options.right.kind() != .name_node) return true;

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return true,
    };

    const left_reference = semantic.reference_bound_named(options.left.span()) orelse return true;
    const right_reference = semantic.reference_bound_named(options.right.span()) orelse return true;
    const left_bound = semantic.reference_at(left_reference).resolution.bound;
    const right_bound = semantic.reference_at(right_reference).resolution.bound;

    return semantic.at(left_bound).scope == semantic.at(right_bound).scope;
}

fn python_statement_assigns_target(
    context: *const Context,
    options: *const struct { statement: PythonView, target: PythonView },
) bool {
    assert(context.front.language == .python);
    assert(options.statement.index() < options.statement.tree.count());
    assert(options.target.index() < options.target.tree.count());

    const end = options.statement.span().end();
    const total = context.front.node_count();
    const limit = @min(total, options.statement.index() + 256);
    const target = options.target;

    for (options.statement.index()..limit) |index| {
        const node = context.view(@intCast(index)).python;
        if (node.span().offset >= end) break;

        switch (node.kind()) {
            .assign => {
                const assign = node.as_assign() orelse continue;
                var targets = assign.targets();

                for (0..targets.remaining) |_| {
                    const lhs = targets.next() orelse break;
                    if (python_lhs_matches_target(context, &.{ .lhs = lhs, .target = target })) {
                        return true;
                    }
                }
            },
            .ann_assign, .async_for, .aug_assign, .delete, .@"for", .named_expr => {
                const lhs = node.child_first() orelse continue;
                if (python_lhs_matches_target(context, &.{ .lhs = lhs, .target = target })) {
                    return true;
                }
            },
            .with_item => {
                const lhs = node.child_at(1) orelse continue;
                if (python_lhs_matches_target(context, &.{ .lhs = lhs, .target = target })) {
                    return true;
                }
            },
            .except_handler, .match_as, .match_mapping, .match_star => {
                if (target.kind() != .name_node) continue;

                const wanted = target.text(context.source);
                var positions = node.positions_of(.identifier);

                for (0..positions.remaining) |_| {
                    const position = positions.next() orelse break;
                    if (std.mem.eql(u8, node.token_at(position).text(context.source), wanted)) {
                        return true;
                    }
                }
            },
            else => {},
        }
    }

    return false;
}

fn python_lhs_matches_target(
    context: *const Context,
    options: *const struct { lhs: PythonView, target: PythonView },
) bool {
    assert(context.front.language == .python);
    assert(options.lhs.index() < options.lhs.tree.count());
    assert(options.target.index() < options.target.tree.count());

    var leaves: no_recursion_mentions.Leaves = .of(options.lhs);

    for (0..python_narrow_work_max) |_| {
        const leaf = leaves.next() orelse break;

        if (python_expression_matches_target(
            context,
            &.{ .left = leaf, .right = options.target },
        )) return true;
    }

    return false;
}

fn python_expression_infer(
    context: *const Context,
    tables: *const PythonTables,
    expression: PythonView,
) ?PythonType {
    assert(context.front.language == .python);
    assert(expression.span().end() <= context.source.len);

    const slot_none: ?UnpackSlot = null;

    return python_expression_infer_slot(context, tables, expression, slot_none);
}

fn python_expression_infer_slot(
    context: *const Context,
    tables: *const PythonTables,
    expression: PythonView,
    slot: ?UnpackSlot,
) ?PythonType {
    assert(context.front.language == .python);
    assert(expression.span().end() <= context.source.len);

    var start: PythonInference = .{
        .counters = .{},
        .expression = expression,
        .steps = undefined,
    };

    if (slot) |held| {
        start.steps[0] = .{ .unpack = held };
        start.counters.step_count = 1;
    }

    var pending: PythonInferences = .{};

    pending.push(&start);

    for (0..expression_attempt_max) |_| {
        var state = pending.pop() orelse return null;

        switch (python_inference_run(context, tables, &state)) {
            .expand => python_display_expand(&pending, &state),
            .failed => {},
            .found => |found| return found,
        }
    }

    return null;
}

fn python_inference_run(
    context: *const Context,
    tables: *const PythonTables,
    state: *PythonInference,
) PythonInferred {
    assert(context.front.language == .python);
    assert(state.counters.step_count <= expression_step_max);

    const counters = &state.counters;
    var resolved: ?PythonType = null;

    for (0..expression_step_max) |_| {
        const current = state.expression;

        switch (python_expression_step(context, tables, current, &state.steps, counters)) {
            .base => |found| {
                resolved = found;
                break;
            },
            .expand => return .expand,
            .failed => return .failed,
            .next => |next| state.expression = next,
        }
    }

    var held = resolved orelse return .failed;
    var index = counters.step_count;

    for (0..counters.step_count) |_| {
        index -= 1;
        held = python_step_apply(context, tables, held, state.steps[index]) orelse return .failed;
    }

    return .{ .found = held };
}

fn python_display_expand(pending: *PythonInferences, state: *const PythonInference) void {
    const display = state.expression;

    assert(display.kind() == .list or display.kind() == .set or display.kind() == .tuple);
    assert(pending.count < expression_pending_max);

    var storage: [expression_pending_max]PythonView = undefined;
    const elements = python_display_elements(display, &storage);
    if (elements.len == 0) return;

    if (state.step_last()) |step| {
        switch (step) {
            .subscript => |slot| if (slot) |index| {
                return python_display_index(pending, state, elements, index);
            },
            .subscript_last => {
                const is_whole = python_child_count(display) == elements.len;
                if (is_whole) {
                    return python_display_index(pending, state, elements, elements.len - 1);
                }
            },
            .unpack => |slot| return python_display_unpack(pending, state, elements, slot),
            else => {},
        }
    }

    python_display_push(pending, state, elements);
}

fn python_display_push(
    pending: *PythonInferences,
    state: *const PythonInference,
    elements: []const PythonView,
) void {
    assert(elements.len <= expression_pending_max);
    assert(pending.count <= expression_pending_max);

    var index = elements.len;

    for (0..elements.len) |_| {
        index -= 1;
        pending.push_element(state, elements[index]);
    }
}

fn python_display_index(
    pending: *PythonInferences,
    state: *const PythonInference,
    elements: []const PythonView,
    index: u64,
) void {
    assert(elements.len > 0);
    assert(state.counters.step_count > 0);

    if (state.expression.kind() == .set) return;

    for (elements, 0..) |element, position| {
        if (element.kind() == .starred) {
            return python_display_push(pending, state, elements[position..]);
        }

        if (position == index) {
            var next = state.popped();

            next.expression = element;

            return pending.push(&next);
        }
    }
}

fn python_display_unpack(
    pending: *PythonInferences,
    state: *const PythonInference,
    elements: []const PythonView,
    slot: UnpackSlot,
) void {
    assert(elements.len > 0);
    assert(state.counters.step_count > 0);
    assert(slot.index <= slot.count_min);

    var next = state.popped();

    if (!slot.is_starred) {
        if (no_recursion_python.unpack_element(state.expression, slot)) |element| {
            next.expression = element;

            return pending.push(&next);
        }
    }

    for (elements) |element| {
        if (element.kind() == .starred) return python_display_push(pending, state, elements);
    }

    if (!slot.is_starred) return;

    const taken = elements.len -| slot.count_min;
    if (taken == 0) return;

    python_display_push(pending, &next, elements[slot.index..][0..taken]);
}

fn python_display_elements(
    display: PythonView,
    out: *[expression_pending_max]PythonView,
) []const PythonView {
    assert(display.index() < display.tree.count());

    var children = display.children();
    var count: u32 = 0;

    for (out) |*item| {
        item.* = children.next() orelse break;
        count += 1;
    }

    assert(count <= out.len);

    return out[0..count];
}

fn python_child_count(view: PythonView) u32 {
    assert(view.index() < view.tree.count());

    var children = view.children();
    var count: u32 = 0;

    for (0..children.remaining) |_| {
        if (children.next() == null) break;

        count += 1;
    }

    assert(count <= view.tree.count());

    return count;
}

fn python_expression_step(
    context: *const Context,
    tables: *const PythonTables,
    current: PythonView,
    steps: *[expression_step_max]PythonStep,
    counters: *StepCounters,
) PythonExprOutcome {
    assert(context.front.language == .python);
    assert(current.index() < current.tree.count());
    assert(counters.step_count <= expression_step_max);
    assert(counters.hop_count <= alias_hop_max);

    const step_count = &counters.step_count;

    switch (current.kind()) {
        .parenthesized => {
            const inner = current.child_first() orelse return .failed;
            return .{ .next = inner };
        },
        .named_expr => {
            const value = current.child_at(1) orelse return .failed;
            return .{ .next = value };
        },
        .list, .set, .tuple => return .expand,
        .await => {
            if (step_count.* >= expression_step_max) return .failed;

            const inner = current.child_first() orelse return .failed;

            steps[step_count.*] = .await_unwrap;
            step_count.* += 1;

            return .{ .next = inner };
        },
        .bool_op => {
            const next = if (current.token_first(.and_keyword) == null)
                current.child_first()
            else
                current.children().last();

            return if (next) |found| .{ .next = found } else .failed;
        },
        .if_exp => {
            const body = current.child_first() orelse return .failed;

            const is_none = if (body.as_constant()) |constant|
                constant.literal_class() == .none
            else
                false;

            const next = if (is_none) current.child_at(2) else body;
            return if (next) |found| .{ .next = found } else .failed;
        },
        .attribute => {
            switch (python_narrow_classes(context, tables, current)) {
                .found => |set| if (set.count == 1) {
                    return .{ .base = .{ .class_index = set.classes[0], .kind = .instance } };
                },
                .none, .stop => {},
            }

            return python_expression_attribute_step(context, current, steps, step_count);
        },
        .subscript => return python_expression_subscript_step(context, current, steps, step_count),
        .call => return python_expression_call_step(context, tables, current, steps, step_count),
        .name_node => return python_expression_name_step(context, tables, current, steps, counters),
        else => return .failed,
    }
}

fn python_expression_attribute_step(
    context: *const Context,
    current: PythonView,
    steps: *[expression_step_max]PythonStep,
    step_count: *u32,
) PythonExprOutcome {
    assert(current.kind() == .attribute);
    assert(step_count.* <= expression_step_max);

    if (step_count.* >= expression_step_max) return .failed;

    const position = callbacks.attribute_name(current) orelse return .failed;
    const span = current.token_at(position).span();

    steps[step_count.*] = if (std.mem.eql(u8, span.text(context.source), "__class__"))
        .type_of
    else
        .{ .attribute = span };

    step_count.* += 1;

    const receiver = current.child_first() orelse return .failed;
    return .{ .next = receiver };
}

fn python_expression_subscript_step(
    context: *const Context,
    current: PythonView,
    steps: *[expression_step_max]PythonStep,
    step_count: *u32,
) PythonExprOutcome {
    assert(current.kind() == .subscript);
    assert(step_count.* <= expression_step_max);

    const index_node = current.child_at(1) orelse return .failed;

    if (index_node.kind() != .slice) {
        if (step_count.* >= expression_step_max) return .failed;

        const text = scan.trim_ascii(index_node.text(context.source));
        const slot: ?u1 = if (std.mem.eql(u8, text, "0"))
            0
        else if (std.mem.eql(u8, text, "1"))
            1
        else
            null;

        steps[step_count.*] = if (std.mem.eql(u8, text, "-1"))
            .subscript_last
        else
            .{ .subscript = slot };

        step_count.* += 1;
    }

    const receiver = current.child_first() orelse return .failed;
    return .{ .next = receiver };
}

fn python_expression_call_step(
    context: *const Context,
    tables: *const PythonTables,
    call_view: PythonView,
    steps: *[expression_step_max]PythonStep,
    step_count: *u32,
) PythonExprOutcome {
    assert(call_view.kind() == .call);
    assert(step_count.* <= expression_step_max);

    const call = call_view.as_call() orelse return .failed;
    const callee = callbacks.unwrap_expression(call.callee() orelse return .failed);

    if (callee.kind() == .name_node) {
        return python_expression_named_call_step(context, tables, call, callee, steps, step_count);
    }

    if (callee.kind() == .attribute) {
        if (step_count.* >= expression_step_max) return .failed;

        const position = callbacks.attribute_name(callee) orelse return .failed;
        const span = callee.token_at(position).span();

        if (std.mem.eql(u8, span.text(context.source), "__class__")) {
            steps[step_count.*] = .construct;
            step_count.* += 1;

            return .{ .next = callee };
        }

        const receiver = callee.child_first() orelse return .failed;

        steps[step_count.*] = .{ .method_call = span };
        step_count.* += 1;

        return .{ .next = receiver };
    }

    if (step_count.* >= expression_step_max) return .failed;

    steps[step_count.*] = .construct;
    step_count.* += 1;

    return .{ .next = callee };
}

fn python_expression_named_call_step(
    context: *const Context,
    tables: *const PythonTables,
    call: scylla.python.Call,
    callee: PythonView,
    steps: *[expression_step_max]PythonStep,
    step_count: *u32,
) PythonExprOutcome {
    assert(callee.kind() == .name_node);
    assert(call.view.span().end() <= context.source.len);
    assert(step_count.* <= expression_step_max);

    if (python_name_is_unshadowed(context, callee, false)) {
        const name = callee.text(context.source);

        if (std.mem.eql(u8, name, "super")) {
            return python_expression_super_step(context, tables, call, callee);
        }

        if (std.mem.eql(u8, name, "type")) {
            if (callbacks.positional_argument(call, 1) != null) return .failed;
            if (step_count.* >= expression_step_max) return .failed;

            const target = callbacks.positional_argument(call, 0) orelse return .failed;

            steps[step_count.*] = .type_of;
            step_count.* += 1;

            return .{ .next = target };
        }

        if (std.mem.eql(u8, name, "enumerate")) {
            if (step_count.* >= expression_step_max) return .failed;

            const target = callbacks.positional_argument(call, 0) orelse return .failed;

            steps[step_count.*] = .enumerate;
            step_count.* += 1;

            return .{ .next = target };
        }

        if (scan.word_in(&python_passthrough_calls, name)) {
            if (step_count.* >= expression_step_max) return .failed;

            const target = callbacks.positional_argument(call, 0) orelse return .failed;

            steps[step_count.*] = .collect;
            step_count.* += 1;

            return .{ .next = target };
        }
    }

    if (python_bound_function_return_type(context, tables, callee)) |parsed| {
        return .{ .base = parsed };
    }

    if (step_count.* >= expression_step_max) return .failed;

    steps[step_count.*] = .construct;
    step_count.* += 1;

    return .{ .next = callee };
}

fn python_expression_super_step(
    context: *const Context,
    tables: *const PythonTables,
    call: scylla.python.Call,
    callee: PythonView,
) PythonExprOutcome {
    assert(context.front.language == .python);
    assert(call.view.index() < call.view.tree.count());
    assert(callee.kind() == .name_node);

    const enclosing = python_enclosing_class_index(tables, callee);

    if (callbacks.positional_argument(call, 0)) |argument_first| {
        if (callbacks.positional_argument(call, 2) != null) return .failed;

        const target = python_class_of_expression(
            context,
            tables,
            argument_first,
            enclosing,
        ) orelse return .failed;

        return .{ .base = .{ .class_index = target, .dynamic = false, .kind = .super_object } };
    }

    if (enclosing >= tables.class_count) return .failed;
    return .{ .base = .{ .class_index = enclosing, .dynamic = false, .kind = .super_object } };
}

fn python_bound_function_return_type(
    context: *const Context,
    tables: *const PythonTables,
    callee: PythonView,
) ?PythonType {
    assert(callee.kind() == .name_node);
    assert(context.front.language == .python);

    const declaration = no_recursion_python.selected_declaration(context, callee) orelse
        return null;

    switch (declaration.kind()) {
        .async_function_def, .function_def => {},
        else => return null,
    }

    const function_def = declaration.as_function() orelse return null;

    if (function_def.returns_annotation()) |returns| {
        const enclosing = python_enclosing_class_index(tables, declaration);
        var parsed = python_type_parse(tables, returns.text(context.source), enclosing) orelse
            return null;

        if (declaration.kind() == .async_function_def) parsed.coroutine = true;

        return parsed;
    }

    const row = function_row_of_node(context, declaration.index()) orelse return null;
    const returned = context.tables.functions()[row].returned_node orelse return null;
    const returned_class = python_class_index_of_node(tables, returned) orelse return null;

    return .{
        .class_index = returned_class,
        .coroutine = declaration.kind() == .async_function_def,
        .kind = .instance,
    };
}

fn python_expression_name_step(
    context: *const Context,
    tables: *const PythonTables,
    name_view: PythonView,
    steps: *[expression_step_max]PythonStep,
    counters: *StepCounters,
) PythonExprOutcome {
    assert(name_view.kind() == .name_node);
    assert(counters.step_count <= expression_step_max);
    assert(counters.hop_count <= alias_hop_max);

    switch (python_narrow_classes(context, tables, name_view)) {
        .found => |set| if (set.count == 1) {
            return .{ .base = .{ .class_index = set.classes[0], .kind = .instance } };
        },
        .none, .stop => {},
    }

    const declaration = no_recursion_python.selected_declaration(context, name_view) orelse
        return .failed;

    switch (declaration.kind()) {
        .class_def => {
            const index = python_class_index_of_node(tables, declaration.index()) orelse
                return .failed;

            return .{ .base = .{ .class_index = index, .dynamic = false, .kind = .class_object } };
        },
        .arg => {
            const found = python_parameter_type(context, tables, declaration) orelse return .failed;
            return .{ .base = found };
        },
        .name_node => {
            switch (python_local_binding_step(context, tables, declaration)) {
                .none => return .failed,
                .resolved => |found| return .{ .base = found },
                .unwind => |item| {
                    if (counters.hop_count >= alias_hop_max) return .failed;

                    counters.hop_count += 1;

                    if (item.step) |step| {
                        if (counters.step_count >= expression_step_max) return .failed;

                        steps[counters.step_count] = step;
                        counters.step_count += 1;
                    }

                    return .{ .next = item.expression };
                },
            }
        },
        else => return .failed,
    }
}

fn python_parameter_type(
    context: *const Context,
    tables: *const PythonTables,
    argument_view: PythonView,
) ?PythonType {
    assert(argument_view.kind() == .arg);
    assert(context.front.language == .python);

    const argument = argument_view.as_argument() orelse return null;
    const arguments = argument_view.parent();

    const function_view: ?PythonView = if (arguments) |argument_list|
        if (argument_list.kind() == .arguments) argument_list.parent() else null
    else
        null;

    if (argument.annotation()) |annotation| {
        const enclosing = python_enclosing_class_index(tables, argument_view);
        const parsed = python_type_parse(tables, annotation.text(context.source), enclosing);

        if (parsed) |found| {
            return python_parameter_wrap_rest(tables, function_view, &argument, found);
        }
    }

    const argument_list = arguments orelse return null;
    if (argument_list.kind() != .arguments) return null;

    const first = argument_list.child_first_of(.arg) orelse return null;
    if (first.index() != argument_view.index()) return null;

    const function = function_view orelse return null;

    switch (function.kind()) {
        .async_function_def, .function_def => {},
        else => return null,
    }

    return python_receiver_parameter_type(context, tables, function);
}

fn python_parameter_wrap_rest(
    tables: *const PythonTables,
    function_view: ?PythonView,
    argument: *const scylla.python.Arg,
    base: PythonType,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(argument.view.kind() == .arg);
    assert(base.class_index == python_class_none or base.class_index < tables.class_count);

    const held = function_view orelse return base;

    switch (held.kind()) {
        .async_function_def, .function_def => {},
        else => return base,
    }

    const function_def = held.as_function() orelse return base;

    return switch (function_def.parameter_class(argument)) {
        .positional_rest => python_step_wrap_collection(tables, base),
        .keyword_rest => python_step_wrap_mapping(tables, base),
        else => base,
    };
}

fn python_receiver_parameter_type(
    context: *const Context,
    tables: *const PythonTables,
    function_view: PythonView,
) ?PythonType {
    assert(context.front.language == .python);
    assert(function_view.kind() == .function_def or function_view.kind() == .async_function_def);

    const block = function_view.parent() orelse return null;
    if (block.kind() != .block) return null;

    const class_node = block.parent() orelse return null;
    if (class_node.kind() != .class_def) return null;

    var class_index: u16 = python_class_none;

    for (tables.classes[0..tables.class_count], 0..) |item, index| {
        if (item.node == class_node.index()) {
            class_index = @intCast(index);
            break;
        }
    }

    if (class_index == python_class_none) return null;

    const row = function_row_of_node(context, function_view.index()) orelse return null;

    for (tables.methods[0..tables.method_count]) |method| {
        if (method.class_index != class_index) continue;
        if (method.row != row) continue;
        if (method.kind == .static_method) return null;

        if (method.kind == .class_method) {
            return .{ .class_index = class_index, .kind = .class_object };
        }

        const method_name = method.name.text(context.source);

        if (std.mem.eql(u8, method_name, "__new__")) {
            return .{ .class_index = class_index, .kind = .class_object };
        }

        if (std.mem.eql(u8, method_name, "__init_subclass__")) {
            return .{ .class_index = class_index, .kind = .class_object };
        }

        return .{ .class_index = class_index, .kind = .instance };
    }

    return null;
}

fn python_local_binding_step(
    context: *const Context,
    tables: *const PythonTables,
    name_node: PythonView,
) PythonLocalStep {
    assert(name_node.kind() == .name_node);
    assert(context.front.language == .python);

    var child = name_node;

    for (0..type_peel_max) |_| {
        const above = child.parent() orelse return .none;

        switch (above.kind()) {
            .parenthesized, .starred => child = above,
            else => break,
        }
    }

    const parent = child.parent() orelse return .none;

    switch (parent.kind()) {
        .async_for, .comprehension, .@"for" => {
            const target = parent.child_first() orelse return .none;
            if (target.index() != child.index()) return .none;

            const iterable = parent.child_at(1) orelse return .none;
            return .{ .unwind = .{ .expression = iterable, .step = .iterator_element } };
        },
        .list, .tuple => {
            if (no_recursion_python.binding_assigned_value(name_node)) |assigned| {
                return .{ .unwind = .{ .expression = assigned, .step = null } };
            }

            return python_unpack_binding_step(&.{ .child = child, .container = parent });
        },
        .ann_assign => return python_ann_assign_binding_step(context, tables, &.{
            .child = child,
            .parent = parent,
        }),
        .assign => {
            const assign = parent.as_assign() orelse return .none;
            const value = assign.value() orelse return .none;
            if (value.index() == child.index()) return .none;
            return .{ .unwind = .{ .expression = value, .step = null } };
        },
        .named_expr => {
            const first = parent.child_first() orelse return .none;
            if (first.index() != child.index()) return .none;

            const value = parent.child_at(1) orelse return .none;
            return .{ .unwind = .{ .expression = value, .step = null } };
        },
        else => return .none,
    }
}

fn python_ann_assign_binding_step(
    context: *const Context,
    tables: *const PythonTables,
    options: *const struct { child: PythonView, parent: PythonView },
) PythonLocalStep {
    assert(options.parent.kind() == .ann_assign);
    assert(context.front.language == .python);

    const first = options.parent.child_first() orelse return .none;
    if (first.index() != options.child.index()) return .none;

    const assign = options.parent.as_assign() orelse return .none;

    if (assign.annotation()) |annotation| {
        const enclosing = python_enclosing_class_index(tables, options.parent);
        const parsed = python_type_parse(tables, annotation.text(context.source), enclosing);
        if (parsed) |found| return .{ .resolved = found };
    }

    const value = assign.value() orelse return .none;
    return .{ .unwind = .{ .expression = value, .step = null } };
}

fn python_unpack_binding_step(
    options: *const struct { child: PythonView, container: PythonView },
) PythonLocalStep {
    assert(options.container.kind() == .tuple or options.container.kind() == .list);
    assert(options.child.index() > options.container.index());

    const container = options.container;
    const slot = no_recursion_python.unpack_slot_of(container, options.child.index()) orelse
        return .none;

    var outer = options.container;

    for (0..type_peel_max) |_| {
        const above = outer.parent() orelse return .none;
        if (above.kind() != .parenthesized) break;

        outer = above;
    }

    const holder = outer.parent() orelse return .none;

    switch (holder.kind()) {
        .async_for, .comprehension, .@"for" => {
            const target = holder.child_first() orelse return .none;
            if (target.index() != outer.index()) return .none;

            if (!slot.is_exact) return .none;
            if (slot.count_min != 2) return .none;

            const iterable = holder.child_at(1) orelse return .none;
            const step: PythonStep = .{ .iterator_pair = @intCast(slot.index) };
            return .{ .unwind = .{ .expression = iterable, .step = step } };
        },
        .assign => {
            const assign = holder.as_assign() orelse return .none;
            const value = assign.value() orelse return .none;
            if (value.index() == outer.index()) return .none;
            return .{ .unwind = .{ .expression = value, .step = .{ .unpack = slot } } };
        },
        else => return .none,
    }
}

fn python_step_apply(
    context: *const Context,
    tables: *const PythonTables,
    current: PythonType,
    step: PythonStep,
) ?PythonType {
    assert(context.front.language == .python);
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);
    assert(current.value_class == python_class_none or current.value_class < tables.class_count);

    assert(switch (step) {
        .attribute, .method_call => |span| span.end() <= context.source.len,
        else => true,
    });

    if (step == .await_unwrap) {
        if (!current.coroutine) return null;

        var awaited = current;
        awaited.coroutine = false;
        return awaited;
    }

    if (current.coroutine) return null;

    switch (step) {
        .attribute => |span| return python_step_attribute(
            context,
            tables,
            current,
            span.text(context.source),
        ),
        .await_unwrap => unreachable,
        .collect => return python_step_collect(tables, current),
        .construct => {
            if (current.kind != .class_object) return null;
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .kind = .instance };
        },
        .enumerate => return python_step_enumerate(tables, current),
        .iterator_element => return python_step_iterator_element(tables, current),
        .iterator_pair => |slot| {
            if (current.kind != .pair_collection) return null;
            return python_pair_slot_type(tables, current, slot);
        },
        .method_call => |span| return python_step_method_call(
            context,
            tables,
            current,
            span.text(context.source),
        ),
        .subscript => |slot| return python_step_subscript(tables, current, slot),
        .subscript_last => return python_step_subscript(tables, current, 1),
        .type_of => {
            if (current.kind != .instance) return null;
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .dynamic = true, .kind = .class_object };
        },
        .unpack => |slot| return python_step_unpack(tables, current, slot),
        .wrap_collection => return python_step_wrap_collection(tables, current),
    }
}

fn python_step_unpack(
    tables: *const PythonTables,
    current: PythonType,
    slot: UnpackSlot,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);
    assert(slot.index <= slot.count_min);

    if (current.kind == .pair) {
        if (slot.count_min != 2) return null;
        if (!slot.is_starred) return python_pair_slot_type(tables, current, @intCast(slot.index));
    }

    if (slot.is_starred) return python_step_collect(tables, current);
    return python_step_iterator_element(tables, current);
}

fn python_step_wrap_collection(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .instance => {
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .depth = 1, .kind = .collection };
        },
        .collection => {
            var next = current;
            next.depth = @max(current.depth, 1) +| 1;
            return next;
        },
        .mapping => {
            if (current.value_kind != .instance) return null;
            if (current.value_class >= tables.class_count) return null;

            return .{
                .class_index = current.value_class,
                .depth = 1,
                .kind = .collection,
                .value_class = current.class_index,
                .value_depth = current.value_depth,
                .value_kind = .mapping,
            };
        },
        .pair => {
            var next = current;
            next.kind = .pair_collection;
            return next;
        },
        else => return null,
    }
}

fn python_step_wrap_mapping(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .instance => {
            if (current.class_index >= tables.class_count) return null;

            return .{
                .class_index = python_class_none,
                .kind = .mapping,
                .value_class = current.class_index,
                .value_depth = 0,
                .value_kind = .instance,
            };
        },
        .collection => {
            if (current.value_kind != .instance) return null;
            if (current.class_index >= tables.class_count) return null;

            return .{
                .class_index = python_class_none,
                .kind = .mapping,
                .value_class = current.class_index,
                .value_depth = @max(current.depth, 1),
                .value_kind = .instance,
            };
        },
        .mapping => {
            if (current.value_kind != .instance) return null;
            if (current.value_class >= tables.class_count) return null;

            return .{
                .class_index = python_class_none,
                .kind = .mapping,
                .value_class = current.value_class,
                .value_depth = current.value_depth,
                .value_kind = .mapping,
            };
        },
        else => return null,
    }
}

fn python_collection_element(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.kind == .collection);

    if (current.class_index >= tables.class_count) return null;

    const depth = @max(current.depth, 1);

    if (depth > 1) {
        var next = current;
        next.depth = depth - 1;
        return next;
    }

    if (current.value_kind == .mapping) {
        return .{
            .class_index = current.value_class,
            .kind = .mapping,
            .value_class = current.class_index,
            .value_depth = current.value_depth,
            .value_kind = .instance,
        };
    }

    return .{ .class_index = current.class_index, .kind = .instance };
}

fn python_value_type_of(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.kind == .mapping or current.kind == .pair or current.kind == .pair_collection);

    if (current.value_class >= tables.class_count) return null;

    if (current.value_kind == .mapping) {
        return .{
            .class_index = python_class_none,
            .kind = .mapping,
            .value_class = current.value_class,
            .value_depth = current.value_depth,
            .value_kind = .instance,
        };
    }

    if (current.value_depth > 0) {
        return .{
            .class_index = current.value_class,
            .depth = current.value_depth,
            .kind = .collection,
        };
    }

    return .{ .class_index = current.value_class, .kind = .instance };
}

fn python_step_collect(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .collection => return current,
        .mapping, .queryset => {
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .depth = 1, .kind = .collection };
        },
        .pair_collection => return current,
        .pair => {
            if (current.value_depth > 0) return null;
            if (current.class_index != current.value_class) return null;
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .depth = 1, .kind = .collection };
        },
        .class_object, .instance, .super_object => return null,
    }
}

fn python_step_enumerate(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .collection => {
            if (current.class_index >= tables.class_count) return null;
            if (current.value_kind == .mapping) return null;

            const depth = @max(current.depth, 1);

            return .{
                .class_index = python_class_none,
                .kind = .pair_collection,
                .value_class = current.class_index,
                .value_depth = depth - 1,
            };
        },
        .mapping, .queryset => {
            if (current.class_index >= tables.class_count) return null;

            return .{
                .class_index = python_class_none,
                .kind = .pair_collection,
                .value_class = current.class_index,
            };
        },
        else => return null,
    }
}

fn python_step_iterator_element(tables: *const PythonTables, current: PythonType) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .collection => return python_collection_element(tables, current),
        .mapping, .queryset => {
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .kind = .instance };
        },
        .pair_collection => {
            var pair = current;
            pair.kind = .pair;
            return pair;
        },
        .pair => {
            if (current.value_depth > 0) return null;
            if (current.class_index != current.value_class) return null;
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .kind = .instance };
        },
        else => return null,
    }
}

fn python_pair_slot_type(tables: *const PythonTables, pair: PythonType, slot: u1) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(pair.kind == .pair or pair.kind == .pair_collection);

    if (slot == 1) return python_value_type_of(tables, pair);
    if (pair.class_index >= tables.class_count) return null;
    return .{ .class_index = pair.class_index, .kind = .instance };
}

fn python_step_subscript(tables: *const PythonTables, current: PythonType, slot: ?u1) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .collection => return python_collection_element(tables, current),
        .queryset => {
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .kind = .instance };
        },
        .mapping => return python_value_type_of(tables, current),
        .pair_collection => {
            var pair = current;
            pair.kind = .pair;
            return pair;
        },
        .pair => {
            if (slot) |chosen| return python_pair_slot_type(tables, current, chosen);
            if (current.value_depth > 0) return null;
            if (current.class_index != current.value_class) return null;
            if (current.class_index >= tables.class_count) return null;
            return .{ .class_index = current.class_index, .kind = .instance };
        },
        else => return null,
    }
}

fn python_step_attribute(
    context: *const Context,
    tables: *const PythonTables,
    current: PythonType,
    name: []const u8,
) ?PythonType {
    assert(context.front.language == .python);
    assert(name.len <= context.source.len);

    if (current.class_index >= tables.class_count) return null;

    if (current.kind == .class_object) {
        if (tables.classes[current.class_index].django_model) {
            if (std.mem.eql(u8, name, "objects")) {
                return .{ .class_index = current.class_index, .kind = .queryset };
            }
        }

        return python_field_lookup(tables, current.class_index, name, true);
    }

    const class_index = current.class_index;
    const include_self = switch (current.kind) {
        .instance => true,
        .super_object => false,
        else => return null,
    };

    if (python_field_lookup(tables, class_index, name, include_self)) |found| {
        return found;
    }

    if (python_method_lookup(tables, &.{
        .class_index = class_index,
        .include_self = include_self,
        .kind = .property_getter,
        .name = name,
    })) |getter| {
        if (getter.returns) |returns| return returns;
    }

    if (!include_self) return null;

    for (tables.reverses[0..tables.reverse_count]) |reverse| {
        if (reverse.target_class != class_index) continue;

        const owner_name = tables.classes[reverse.owner_class].name.text(context.source);

        if (reverse.one_to_one) {
            if (std.ascii.eqlIgnoreCase(name, owner_name)) {
                return .{ .class_index = reverse.owner_class, .kind = .instance };
            }

            continue;
        }

        if (!std.mem.endsWith(u8, name, "_set")) continue;
        if (std.ascii.eqlIgnoreCase(name[0 .. name.len - 4], owner_name)) {
            return .{ .class_index = reverse.owner_class, .kind = .queryset };
        }
    }

    return null;
}

fn python_step_method_call(
    context: *const Context,
    tables: *const PythonTables,
    current: PythonType,
    name: []const u8,
) ?PythonType {
    assert(context.front.language == .python);
    assert(name.len <= context.source.len);
    assert(current.class_index == python_class_none or current.class_index < tables.class_count);

    switch (current.kind) {
        .mapping => return python_step_mapping_method(tables, current, name),
        .collection => {
            if (current.class_index >= tables.class_count) return null;
            if (std.mem.eql(u8, name, "copy")) return current;
            if (std.mem.eql(u8, name, "pop")) return python_collection_element(tables, current);
            return null;
        },
        .queryset => {
            if (current.class_index >= tables.class_count) return null;
            if (scan.word_in(&python_queryset_chains, name)) return current;
            if (scan.word_in(&python_queryset_singles, name)) {
                return .{ .class_index = current.class_index, .kind = .instance };
            }

            return null;
        },
        .class_object, .instance, .super_object => {
            if (current.class_index >= tables.class_count) return null;

            const method = python_method_lookup(tables, &.{
                .class_index = current.class_index,
                .include_self = current.kind != .super_object,
                .kind = null,
                .name = name,
            });

            const found = method orelse return null;
            var returns = found.returns orelse return null;

            if (found.is_async) returns.coroutine = true;

            return returns;
        },
        else => return null,
    }
}

fn python_step_mapping_method(
    tables: *const PythonTables,
    current: PythonType,
    name: []const u8,
) ?PythonType {
    assert(current.kind == .mapping);
    assert(tables.class_count <= python_class_count_max);

    if (std.mem.eql(u8, name, "values")) {
        if (current.value_class >= tables.class_count) return null;

        if (current.value_kind == .mapping) {
            return .{
                .class_index = current.value_class,
                .depth = 1,
                .kind = .collection,
                .value_class = python_class_none,
                .value_depth = current.value_depth,
                .value_kind = .mapping,
            };
        }

        return .{
            .class_index = current.value_class,
            .depth = current.value_depth +| 1,
            .kind = .collection,
        };
    }

    if (std.mem.eql(u8, name, "keys")) {
        if (current.class_index >= tables.class_count) return null;
        return .{ .class_index = current.class_index, .depth = 1, .kind = .collection };
    }

    if (std.mem.eql(u8, name, "items")) {
        return .{
            .class_index = current.class_index,
            .kind = .pair_collection,
            .value_class = current.value_class,
            .value_depth = current.value_depth,
            .value_kind = current.value_kind,
        };
    }

    const reads_value = reads_value: {
        if (std.mem.eql(u8, name, "get")) break :reads_value true;
        if (std.mem.eql(u8, name, "pop")) break :reads_value true;

        break :reads_value std.mem.eql(u8, name, "setdefault");
    };

    if (reads_value) return python_value_type_of(tables, current);

    return null;
}

fn python_type_parse(
    tables: *const PythonTables,
    raw_text: []const u8,
    enclosing_class: u16,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(raw_text.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    var text = raw_text;
    var coroutine = false;

    for (0..type_peel_max) |_| {
        text = python_type_peel(text) orelse return null;

        const parts = python_split_subscript(text) orelse break;
        const short = after_last_dot(parts.head);

        if (std.mem.eql(u8, short, "Awaitable")) {
            coroutine = true;
            text = parts.inner;

            continue;
        }

        if (std.mem.eql(u8, short, "Coroutine")) {
            const arguments = python_split_top_level(parts.inner, ',');
            if (arguments.overflowed) return null;
            if (arguments.count != 3) return null;

            coroutine = true;
            text = arguments.items[2];

            continue;
        }

        break;
    }

    var parsed = python_type_parse_inner(tables, text, enclosing_class) orelse return null;

    if (coroutine) parsed.coroutine = true;

    return parsed;
}

fn python_type_parse_inner(
    tables: *const PythonTables,
    text: []const u8,
    enclosing_class: u16,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(text.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    if (python_split_subscript(text)) |parts| {
        const short = after_last_dot(parts.head);

        if (scan.word_in(&python_type_names, short)) {
            const class_index = python_type_leaf_class(tables, parts.inner, enclosing_class) orelse
                return null;

            return .{ .class_index = class_index, .dynamic = true, .kind = .class_object };
        }

        if (std.mem.eql(u8, short, "QuerySet")) {
            const class_index = python_type_leaf_class(tables, parts.inner, enclosing_class) orelse
                return null;

            return .{ .class_index = class_index, .kind = .queryset };
        }

        if (scan.word_in(&python_collection_types, short)) {
            return python_type_collection_parse(tables, parts.inner, enclosing_class);
        }

        if (scan.word_in(&python_tuple_names, short)) {
            return python_type_tuple_parse(tables, parts.inner, enclosing_class);
        }

        if (scan.word_in(&python_mapping_types, short)) {
            return python_type_mapping_parse(tables, parts.inner, enclosing_class);
        }

        const generic = python_type_leaf_class(tables, text, enclosing_class) orelse return null;

        return .{ .class_index = generic, .kind = .instance };
    }

    const class_index = python_class_lookup(tables, text, enclosing_class) orelse return null;

    return .{ .class_index = class_index, .kind = .instance };
}

fn python_type_unwrap_sequence(
    tables: *const PythonTables,
    raw_text: []const u8,
    enclosing_class: u16,
) ?PythonSeqUnwrap {
    assert(tables.class_count <= python_class_count_max);
    assert(raw_text.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    var current = raw_text;
    var depth: u8 = 0;

    for (0..type_peel_max) |_| {
        const peeled = python_type_peel(current) orelse return null;

        if (python_type_leaf_class(tables, peeled, enclosing_class)) |class_index| {
            return .{ .class_index = class_index, .depth = depth };
        }

        const parts = python_split_subscript(peeled) orelse return null;
        const short = after_last_dot(parts.head);

        const is_sequence = scan.word_in(&python_collection_types, short) or
            std.mem.eql(u8, short, "QuerySet");

        if (is_sequence) {
            depth +|= 1;
            current = parts.inner;

            continue;
        }

        if (scan.word_in(&python_tuple_names, short)) {
            const elements = python_split_top_level(parts.inner, ',');
            if (elements.overflowed) return null;
            if (elements.count == 0) return null;

            const repeats = elements.count == 1 or
                (elements.count == 2 and std.mem.eql(u8, elements.items[1], "..."));

            if (repeats) {
                depth +|= 1;
                current = elements.items[0];

                continue;
            }
        }

        return null;
    }

    return null;
}

fn python_type_collection_parse(
    tables: *const PythonTables,
    inner: []const u8,
    enclosing_class: u16,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(inner.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    if (python_type_unwrap_sequence(tables, inner, enclosing_class)) |sequence| {
        return .{
            .class_index = sequence.class_index,
            .depth = sequence.depth +| 1,
            .kind = .collection,
        };
    }

    const peeled = python_type_peel(inner) orelse return null;
    const parts = python_split_subscript(peeled) orelse return null;
    const short = after_last_dot(parts.head);

    if (scan.word_in(&python_tuple_names, short)) {
        const elements = python_split_top_level(parts.inner, ',');
        if (elements.overflowed) return null;
        if (elements.count != 2) return null;

        const first = elements.items[0];
        const second = elements.items[1];

        var pair = python_type_pair_parse(
            tables,
            &.{ .first = first, .second = second },
            enclosing_class,
        ) orelse return null;

        pair.kind = .pair_collection;

        return pair;
    }

    if (!scan.word_in(&python_mapping_types, short)) return null;

    const mapped = python_type_mapping_parse(tables, parts.inner, enclosing_class) orelse
        return null;
    if (mapped.value_kind != .instance) return null;
    if (mapped.value_class >= tables.class_count) return null;

    return .{
        .class_index = mapped.value_class,
        .depth = 1,
        .kind = .collection,
        .value_class = mapped.class_index,
        .value_depth = mapped.value_depth,
        .value_kind = .mapping,
    };
}

fn python_type_tuple_parse(
    tables: *const PythonTables,
    inner: []const u8,
    enclosing_class: u16,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(inner.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    const parts = python_split_top_level(inner, ',');
    if (parts.overflowed) return null;
    if (parts.count == 0) return null;

    if (parts.count == 1) {
        return python_type_collection_parse(tables, parts.items[0], enclosing_class);
    }

    if (parts.count == 2) {
        const first = parts.items[0];
        const second = parts.items[1];
        if (std.mem.eql(u8, second, "...")) {
            return python_type_collection_parse(tables, first, enclosing_class);
        }

        return python_type_pair_parse(
            tables,
            &.{ .first = first, .second = second },
            enclosing_class,
        );
    }

    const head = parts.items[0];
    const first = python_type_unwrap_sequence(tables, head, enclosing_class) orelse return null;

    for (parts.items[1..parts.count]) |item| {
        const next = python_type_unwrap_sequence(tables, item, enclosing_class) orelse return null;
        if (next.class_index != first.class_index) return null;
        if (next.depth != first.depth) return null;
    }

    return .{ .class_index = first.class_index, .depth = first.depth +| 1, .kind = .collection };
}

fn python_type_pair_parse(
    tables: *const PythonTables,
    options: *const struct { first: []const u8, second: []const u8 },
    enclosing_class: u16,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(options.first.len <= tables.source.len);
    assert(options.second.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    const first = python_type_leaf_class(tables, options.first, enclosing_class) orelse
        python_class_none;
    const second = python_type_unwrap_sequence(tables, options.second, enclosing_class);
    const second_class = if (second) |sequence| sequence.class_index else python_class_none;
    const second_depth = if (second) |sequence| sequence.depth else 0;

    if (first == python_class_none) {
        if (second_class == python_class_none) return null;
    }

    return .{
        .class_index = first,
        .kind = .pair,
        .value_class = second_class,
        .value_depth = second_depth,
    };
}

fn python_type_mapping_parse(
    tables: *const PythonTables,
    inner: []const u8,
    enclosing_class: u16,
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(inner.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    const parts = python_split_top_level(inner, ',');
    if (parts.overflowed) return null;
    if (parts.count != 2) return null;

    const key = python_type_leaf_class(tables, parts.items[0], enclosing_class) orelse
        python_class_none;

    const value_raw = parts.items[1];

    if (python_type_unwrap_sequence(tables, value_raw, enclosing_class)) |sequence| {
        return .{
            .class_index = key,
            .kind = .mapping,
            .value_class = sequence.class_index,
            .value_depth = sequence.depth,
        };
    }

    if (python_type_nested_mapping_parse(
        tables,
        value_raw,
        .{ .enclosing_class = enclosing_class, .key = key },
    )) |sub| {
        return sub;
    }

    if (key == python_class_none) return null;
    return .{ .class_index = key, .kind = .mapping, .value_class = python_class_none };
}

fn python_type_nested_mapping_parse(
    tables: *const PythonTables,
    raw_value: []const u8,
    options: struct { enclosing_class: u16, key: u16 },
) ?PythonType {
    assert(tables.class_count <= python_class_count_max);
    assert(raw_value.len <= tables.source.len);
    assert(options.key == python_class_none or options.key < tables.class_count);
    assert(options.enclosing_class == python_class_none or
        options.enclosing_class < tables.class_count);

    const peeled = python_type_peel(raw_value) orelse return null;
    const sub = python_split_subscript(peeled) orelse return null;
    if (!scan.word_in(&python_mapping_types, after_last_dot(sub.head))) return null;

    const nested = python_split_top_level(sub.inner, ',');
    if (nested.overflowed) return null;
    if (nested.count != 2) return null;

    const sequence = python_type_unwrap_sequence(
        tables,
        nested.items[1],
        options.enclosing_class,
    ) orelse return null;

    return .{
        .class_index = options.key,
        .kind = .mapping,
        .value_class = sequence.class_index,
        .value_depth = sequence.depth,
        .value_kind = .mapping,
    };
}

fn python_type_leaf_class(
    tables: *const PythonTables,
    raw_text: []const u8,
    enclosing_class: u16,
) ?u16 {
    assert(tables.class_count <= python_class_count_max);
    assert(raw_text.len <= tables.source.len);
    assert(enclosing_class == python_class_none or enclosing_class < tables.class_count);

    const text = python_type_peel(raw_text) orelse return null;

    if (python_split_subscript(text)) |parts| {
        const short = after_last_dot(parts.head);
        if (scan.word_in(&python_special_generics, short)) return null;
        if (scan.word_in(&python_collection_types, short)) return null;
        if (scan.word_in(&python_mapping_types, short)) return null;

        return python_class_lookup(tables, parts.head, enclosing_class);
    }

    return python_class_lookup(tables, text, enclosing_class);
}

fn python_type_peel(raw_text: []const u8) ?[]const u8 {
    assert(raw_text.len <= std.math.maxInt(u32));

    var text = raw_text;

    for (0..type_peel_max) |_| {
        text = scan.trim_ascii(text);
        if (text.len == 0) return null;

        if (python_strip_parens(text)) |inner| {
            text = inner;
            continue;
        }

        if (python_strip_quoted(text)) |inner| {
            text = inner;
            continue;
        }

        switch (python_unwrap_delimited_none(text, '|')) {
            .absent => {},
            .ambiguous => return null,
            .single => |inner| {
                text = inner;
                continue;
            },
        }

        const subscript = python_split_subscript(text) orelse break;
        const short = after_last_dot(subscript.head);

        if (scan.word_in(&python_wrapper_types, short)) {
            text = subscript.inner;
            continue;
        }

        if (std.mem.eql(u8, short, "Annotated")) {
            const parts = python_split_top_level(subscript.inner, ',');
            if (parts.count == 0) return null;

            text = parts.items[0];
            continue;
        }

        if (std.mem.eql(u8, short, "Union")) {
            text = switch (python_unwrap_delimited_none(subscript.inner, ',')) {
                .single => |inner| inner,
                .absent, .ambiguous => return null,
            };
            continue;
        }

        break;
    }

    assert(text.len <= raw_text.len);

    return if (text.len == 0) null else text;
}

fn python_strip_parens(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return null;
    if (text[0] != '(') return null;
    if (text[text.len - 1] != ')') return null;

    var depth: u32 = 0;
    var quote: u8 = 0;
    var escaped = false;

    for (text[0 .. text.len - 1], 0..) |byte, index| {
        if (quote != 0) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == quote) {
                quote = 0;
            } else {}

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return null;

                depth -= 1;

                if (depth != 0) continue;
                if (index > 0) return null;
            },
            else => {},
        }
    }

    if (depth != 1) return null;

    const inner = text[1 .. text.len - 1];

    assert(inner.len + 2 == text.len);

    return inner;
}

fn python_strip_quoted(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return null;

    const quote = text[0];

    switch (quote) {
        '"', '\'' => {},
        else => return null,
    }
    if (text[text.len - 1] != quote) return null;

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

        if (byte == quote) return null;
    }

    if (escaped) return null;

    const inner = text[1 .. text.len - 1];

    assert(inner.len + 2 == text.len);

    return inner;
}

fn python_is_none_type(raw: []const u8) bool {
    assert(raw.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(raw);

    assert(trimmed.len <= raw.len);

    const unwrapped = python_strip_quoted(trimmed) orelse trimmed;

    return std.mem.eql(u8, unwrapped, "None");
}

fn python_unwrap_delimited_none(text: []const u8, delimiter: u8) UnwrapUnion {
    assert(text.len <= std.math.maxInt(u32));
    assert(delimiter == '|' or delimiter == ',');

    const parts = python_split_top_level(text, delimiter);

    assert(parts.count <= SplitParts.split_part_count_max);

    if (parts.overflowed) return .ambiguous;
    if (parts.count == 0) return .absent;

    if (delimiter == '|') {
        if (parts.count == 1) return .absent;
    }

    var found: ?[]const u8 = null;

    for (parts.items[0..parts.count]) |part| {
        if (python_is_none_type(part)) continue;
        if (found != null) return .ambiguous;

        found = part;
    }

    return if (found) |inner| .{ .single = inner } else .ambiguous;
}

fn python_split_subscript(text: []const u8) ?SubscriptParts {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return null;
    if (text[text.len - 1] != ']') return null;

    var open: ?usize = null;
    var depth: u32 = 0;
    var quote: u8 = 0;
    var escaped = false;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == quote) {
                quote = 0;
            } else {}

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            '[' => {
                if (open == null) {
                    if (depth == 0) open = index;
                }

                depth += 1;
            },
            '(', '{' => depth += 1,
            ']', ')', '}' => {
                if (depth == 0) return null;

                depth -= 1;

                if (open == null) continue;
                if (depth != 0) continue;
                if (index + 1 < text.len) return null;
            },
            else => {},
        }
    }

    const start = open orelse return null;
    if (depth != 0) return null;

    const head = scan.trim_ascii(text[0..start]);
    const inner = scan.trim_ascii(text[start + 1 .. text.len - 1]);
    if (head.len == 0) return null;
    if (inner.len == 0) return null;

    assert(head.len + inner.len < text.len);

    return .{ .head = head, .inner = inner };
}

fn python_split_top_level(text: []const u8, delimiter: u8) SplitParts {
    assert(text.len <= std.math.maxInt(u32));
    assert(delimiter == ',' or delimiter == '|');

    var result: SplitParts = .{};
    var start: usize = 0;
    var depth: u32 = 0;
    var quote: u8 = 0;
    var escaped = false;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == quote) {
                quote = 0;
            } else {}

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => {
                if (depth != 0) continue;
                if (byte != delimiter) continue;

                const item = scan.trim_ascii(text[start..index]);

                if (item.len > 0) {
                    if (result.count < SplitParts.split_part_count_max) {
                        result.items[result.count] = item;
                        result.count += 1;
                    } else {
                        result.overflowed = true;
                    }
                }

                start = index + 1;
            },
        }
    }

    const tail = scan.trim_ascii(text[start..text.len]);

    if (tail.len > 0) {
        if (result.count < SplitParts.split_part_count_max) {
            result.items[result.count] = tail;
            result.count += 1;
        } else {
            result.overflowed = true;
        }
    }

    return result;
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

test "a private zig function called only at compile time is exempt" {
    const comptime_only = "fn embed(comptime path: []const u8) []const u8 {\n    return comptime" ++
        " expand(path);\n}\n\nfn expand(text: []const u8) []const u8 {\n    if (text.len == 0) r" ++
        "eturn text;\n\n    return expand(text[1..]);\n}\n";

    const runtime = "fn embed(path: []const u8) []const u8 {\n    return expand(path);\n}\n\n" ++
        "fn expand(text: []const u8) []const u8 {\n    if (text.len == 0) return text;\n\n" ++
        "    return expand(text[1..]);\n}\n";

    const public = "fn embed(comptime path: []const u8) []const u8 {\n    return comptime expand" ++
        "(path);\n}\n\npub fn expand(text: []const u8) []const u8 {\n    if (text.len == 0) retu" ++
        "rn text;\n\n    return expand(text[1..]);\n}\n";

    try testing.expect_quiet(@This(), .zig, comptime_only);
    try expect_count(.zig, runtime, 1);
    try expect_count(.zig, public, 1);
}

test "a self call on a method the container lacks binds nothing" {
    const source = "class A:\n    def run(self):\n        return self.helper()\n\n\ndef " ++
        "helper():\n    a = A()\n    return a.run()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a self call through a field resolves by the field type" {
    const source = "struct Inner;\n\nimpl Inner {\n    fn step(&self, outer: &Outer) -> u32 {\n " ++
        "       outer.run()\n    }\n}\n\nstruct Outer {\n    inner: Inner,\n}\n\nimpl Outer {\n " ++
        "   fn run(&self) -> u32 {\n        self.inner.step(self)\n    }\n}\n";

    try expect_count(.rust, source, 2);
}

test "an associated path call resolves by the enclosing container" {
    const source = "struct A;\n\nimpl A {\n    fn run(&self) -> u32 {\n        " ++
        "Self::run(self)\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a trait method whose body only calls its namesake delegates to the inherent method" {
    const source = "struct Listener;\n\nimpl Listener {\n    fn poll_accept(&mut self, cx: u32) " ++
        "-> u32 {\n        cx\n    }\n}\n\nimpl Accept for Listener {\n    fn poll_accept(&mut s" ++
        "elf, cx: u32) -> u32 {\n        Self::poll_accept(self, cx)\n    }\n\n    fn kill(&mut " ++
        "self) -> u32 {\n        unsafe { self.kill() }\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a trait method whose first statement calls its namesake delegates" {
    const source = "impl<T: Writer> Erased for T {\n    fn rename(&self, from: &Path, to: &Path)" ++
        " -> Boxed {\n        Box::pin(Self::rename(self, from, to))\n    }\n\n    fn read(&self" ++
        ", path: &Path) -> Result<Reader> {\n        let reader = Self::read(self, path)?;\n\n  " ++
        "      Ok(Box::new(reader))\n    }\n\n    fn iter(&self) -> Iter {\n        self.iter()." ++
        "copied()\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a call that cannot reach the function closes no cycle" {
    const source = "impl<I: Sorted> Phase<I> {\n    pub fn sort(&mut self) {\n        I::sort(&m" ++
        "ut self.items);\n    }\n}\n\nimpl Ray {\n    fn upscaled(context: &Context) -> u32 {\n " ++
        "       context.upscaled()\n    }\n}\n\nimpl Small {\n    fn drain(&mut self) -> Vec<u32" ++
        "> {\n        if self.empty() {\n            return Vec::new();\n        }\n\n        se" ++
        "lf.drain(..).collect()\n    }\n}\n";

    const reachable = "impl Small {\n    fn drain(&mut self, count: u32, step: u32) -> u32 {\n" ++
        "        if count == 0 {\n            return 0;\n        }\n\n" ++
        "        self.drain(count - 1, step)\n    }\n}\n\nimpl<T: Walk> Walk for T {\n" ++
        "    fn walk(&self, depth: u32) -> u32 {\n        if depth == 0 {\n" ++
        "            return 0;\n        }\n\n        T::walk(self, depth - 1)\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, reachable, 2);
}

test "a trait implementation whose header wraps before its for still delegates" {
    const source = "impl<T: Ord, const N: usize> From<Unique<T, N>>\n    for BTreeSet<T>\n{\n   " ++
        " fn from(value: Unique<T, N>) -> Self {\n        BTreeSet::from(value.0)\n    }\n}\n";

    const inherent = "impl<T: Ord, const N: usize> Unique<T, N>\nwhere\n    T: Clone,\n{\n" ++
        "    fn from(value: Unique<T, N>) -> Self {\n        Self::from(value)\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, inherent, 1);
}

test "a trait method that calls itself beside other work is reported" {
    const source = "struct Tester;\n\nimpl Future for Tester {\n" ++
        "    fn poll(&mut self, cx: u32) -> u32 {\n        if cx == 0 {\n" ++
        "            return 0;\n        }\n\n        self.poll(cx - 1)\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a class method call through cls resolves by the class" {
    const source = "class A:\n    @classmethod\n    def make(cls):\n        return cls.make()\n";

    try expect_count(.python, source, 1);
}

test "a lifetime is not a receiver type" {
    const source = "pub struct Held<'a> {\n    values: Vec<&'a str>,\n}\n\nimpl<'a> Held<'a> " ++
        "{\n    pub fn strip(&self, name: &'a str) -> Option<&'a str> {\n        " ++
        "name.strip(self.values[0])\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a this alias names an anonymous container" {
    const source = "pub fn HeldType(comptime T: type) type {\n    return struct {\n        " ++
        "const Held = @This();\n\n        pub fn first(self: *Held) void " ++
        "{\n            self.second();\n        }\n\n        pub fn second(self: " ++
        "*Held) void {\n            self.first();\n        }\n    };\n}\n";

    try expect_count(.zig, source, 2);
}

test "a value bound from a self member is not the container" {
    const source = "class Loader:\n    def templates(self):\n        loader = " ++
        "self.app.loader\n        return loader.templates()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a tuple field is a chain step" {
    const source = "struct Held(Vec<u8>);\n\nimpl Held {\n    fn len(&self) -> usize " ++
        "{\n        self.0.len()\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a range element resolves through the type switch case" {
    const source = "package main\n\ntype Value struct {\n\tvalue any\n}\n\nfunc (v Value) Repr()" ++
        " string {\n\tswitch x := v.value.(type) {\n\tcase []Value:\n\t\tfor i, v := range x {\n" ++
        "\t\t\t_ = i\n\t\t\tv.Repr()\n\t\t}\n\t}\n\treturn \"\"\n}\n";

    try expect_count(.go, source, 1);
}

test "a range element resolves through the parameter type" {
    const source = "const Item = struct {\n    fn run(self: *const Item, items: []const Item) " ++
        "void {\n        for (items) |item| {\n            " ++
        "item.run(items);\n        }\n    }\n};\n";

    try expect_count(.zig, source, 1);
}

test "a self call is reported" {
    const source = "fn walk(node: u32) {\n    walk(node);\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "walk") != null);
}

test "mutual recursion is reported" {
    const source = "fn ping(value: u32) {\n    pong(value);\n}\n\n" ++
        "fn pong(value: u32) {\n    ping(value);\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "ping") != null);
}

test "a qualified call through a field is quiet" {
    const source = "fn deinit(self: *Client) void {\n    self.pool.deinit();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a call to another function is quiet" {
    const source = "fn walk(node: u32) {\n    step(node);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a class method cycle through this is reported" {
    const source = "class Walker {\n    walk(node) {\n        return this.helper(node);\n    " ++
        "}\n\n    helper(node) {\n        return this.walk(node);\n    }\n}\n";

    try expect_count(.javascript, source, 2);
}

test "a lambda bound to a name that calls itself is reported" {
    const source = "const arrow = (d) => arrow(d - 1);\n\nconst viaConst = function (d) {\n    " ++
        "return viaConst(d - 1);\n};\n";

    try expect_count(.typescript, source, 2);
}

test "a go variable assigned a recursive literal is reported" {
    const source = "package main\n\nfunc run() int {\n\tvar inner func(int) int\n\tinner = " ++
        "func(d int) int {\n\t\treturn inner(d - 1)\n\t}\n\treturn inner(3)\n}\n";

    try expect_count(.go, source, 1);
}

test "a zig cycle through a local container is reported" {
    const source = "const S = struct {\n    fn step(d: u32) u32 {\n        return viaStruct(d - " ++
        "1);\n    }\n};\n\nfn viaStruct(d: u32) u32 {\n    return S.step(d);\n}\n";

    try expect_count(.zig, source, 2);
}

test "a self call inside a template substitution anchors at the call" {
    const source = "function walk(node) {\n    return `${walk(node.next)}`;\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 2, 15 }});
}

test "a call through the this builtin or its alias resolves by the container" {
    const alias = "const Walker = struct {\n    const Self = " ++ "@This();\n\n" ++
        "    fn walk(self: Self, n: u32) u32 {\n        if (n == 0) return 0;\n\n" ++
        "        return Self.walk(self, n - 1);\n    }\n};\n";

    const builtin = "const Walker = struct {\n    fn walk(self: @This(), n: u32) u32 {\n        " ++
        "if (n == 0) return 0;\n\n        return @This().walk(self, n - 1);\n    }\n};\n";

    const parameter = "const Node = struct {\n    next: ?*Node,\n\n" ++
        "    fn walk(self: *const @This()) u32 {\n        if (self.next == null) return 0;\n\n" ++
        "        return self.walk();\n    }\n};\n";

    try expect_count(.zig, alias, 1);
    try expect_count(.zig, builtin, 1);
    try expect_count(.zig, parameter, 1);
}

test "a zig file struct closes a cycle through its this alias like a named struct" {
    const file = "const Node = @This();\n\nnext: ?*const Node,\n\nfn walk(self: *const Node) u32" ++
        " {\n    const next = self.next orelse return 0;\n\n    return 1 + next.walk();\n}\n\nfn" ++
        " count(self: *const Node) u32 {\n    return Node.count(self);\n}\n\nfn spin(self: *cons" ++
        "t Node) void {\n    self.spin();\n}\n";

    const named = "const Node = struct {\n    next: ?*const Node,\n\n    fn walk(self: *const No" ++
        "de) u32 {\n        const next = self.next orelse return 0;\n\n        return 1 + next.w" ++
        "alk();\n    }\n};\n";

    try testing.expect_anchors(@This(), .zig, file, &.{ .{ 8, 16 }, .{ 12, 12 }, .{ 16, 5 } });
    try testing.expect_anchors(@This(), .zig, named, &.{.{ 7, 20 }});
}

test "a receiver bound without a type takes the type it was bound from" {
    const capture = "const Node = struct {\n    left: ?*Node,\n\n    fn depth(node: *const Node)" ++
        " u32 {\n        if (node.left) |child| return 1 + child.depth();\n\n        return 0;\n" ++
        "    }\n};\n";

    const unwrapped = "const Node = struct {\n    left: ?*Node,\n\n    fn depth(node: *const Nod" ++
        "e) u32 {\n        const child = node.left orelse return 0;\n\n        return 1 + child." ++
        "depth();\n    }\n};\n";

    const chained = "const Node = struct {\n    left: ?*Node,\n\n    fn depth(node: *const Node)" ++
        " u32 {\n        if (node.left == null) return 0;\n\n        const left = node.left.?;\n" ++
        "        const child = left;\n\n        return 1 + child.depth();\n    }\n};\n";

    const other = "const Leaf = struct {\n    fn depth(leaf: *const Leaf) u32 {\n        _ = lea" ++
        "f;\n\n        return 0;\n    }\n};\n\nconst Node = struct {\n    leaf: ?*Leaf,\n\n    f" ++
        "n depth(node: *const Node) u32 {\n        const leaf = node.leaf orelse return 0;\n\n  " ++
        "      return 1 + leaf.depth();\n    }\n};\n";

    try expect_count(.zig, capture, 1);
    try expect_count(.zig, unwrapped, 1);
    try expect_count(.zig, chained, 1);
    try testing.expect_quiet(@This(), .zig, other);
}

test "a call through the call builtin is a call of the function it names" {
    const forwarded = "fn spin(n: u32) u32 {\n    if (n == 0) return 0;\n\n" ++
        "    return @call(.auto, spin, .{n - 1});\n}\n";

    const forwarded_method = "const Walker = struct {\n    const Self = " ++ "@This();\n\n" ++
        "    fn walk(self: Self, n: u32) u32 {\n        if (n == 0) return 0;\n\n" ++
        "        return @call(.always_tail, Self.walk, .{ self, n - 1 });\n    }\n};\n";

    try expect_count(.zig, forwarded, 1);
    try expect_count(.zig, forwarded_method, 1);
}

test "a runtime self call that keeps its type argument is reported" {
    const kept_type = "fn count(comptime T: type, n: u32) u32 {\n    if (n == 0) return 0;\n\n" ++
        "    return count(T, n - 1);\n}\n";

    const python_type = "def count(kind: type, n):\n    if n == 0:\n        return 0\n" ++
        "    return count(kind, n - 1)\n";

    try expect_count(.zig, kept_type, 1);
    try expect_count(.python, python_type, 1);
}

test "a self call that changes a comptime argument instantiates another function" {
    const changed = "fn depth(comptime T: type) u32 {\n    return switch (@typeInfo(T)) {\n     " ++
        "   .pointer => |pointer| 1 + depth(pointer.child),\n        else => 0,\n    };\n}\n\nfn" ++
        " fib(comptime n: u32) u32 {\n    if (n < 2) return n;\n\n    return fib(n - 1) + fib(n " ++
        "- 2);\n}\n\nfn List(comptime T: type, comptime n: u32) type {\n    if (n == 0) return T" ++
        ";\n\n    return List([2]T, n - 1);\n}\n";

    try testing.expect_quiet(@This(), .zig, changed);
}

test "a cycle that changes a comptime argument on every turn instantiates other functions" {
    const descending = "fn parse(comptime T: type, input: []const u8) usize {\n    return switch" ++
        " (@typeInfo(T)) {\n        .array => |array| parse_array(T, array.child, input),\n     " ++
        "   else => input.len,\n    };\n}\n\nfn parse_array(comptime T: type, comptime Child: ty" ++
        "pe, input: []const u8) usize {\n    _ = T;\n\n    return parse(Child, input) + 1;\n}\n";

    const forwarded = "fn even(comptime T: type, n: T) bool {\n    if (n == 0) return true;\n\n" ++
        "    return odd(T, n - 1);\n}\n\nfn odd(comptime T: type, n: T) bool {\n" ++
        "    if (n == 0) return false;\n\n    return even(T, n - 1);\n}\n";

    const outside = "fn depth(comptime T: type, n: u32) u32 {\n    return switch (@typeInfo(T)) " ++
        "{\n        .pointer => |pointer| depth(pointer.child, n) + count(T, n),\n        else =" ++
        "> n,\n    };\n}\n\nfn count(comptime T: type, n: u32) u32 {\n    if (n == 0) return 0;" ++
        "\n\n    return count(T, n - 1) + 1;\n}\n";

    const fixed = "const Kind = enum { branch, loop };\n\nfn walk(comptime kind: Kind, depth: u3" ++
        "2) u32 {\n    if (depth == 0) return 0;\n\n    return body(depth - 1) + @backingInt(kin" ++
        "d);\n}\n\nfn body(depth: u32) u32 {\n    return walk(.branch, depth);\n}\n";

    try testing.expect_quiet(@This(), .zig, descending);
    try expect_count(.zig, forwarded, 2);
    try expect_count(.zig, outside, 1);
    try expect_count(.zig, fixed, 2);
}

test "a constant comptime argument changes the instantiation only under a comptime guard" {
    const guarded = "const Option = enum { wide, narrow };\n\nfn widen(comptime T: type, value: " ++
        "u8) u64 {\n    if (T == u8) return widen(u16, value);\n\n    return @as(T, value);\n}\n" ++
        "\nfn size(comptime option: Option) u32 {\n    return switch (option) {\n        .wide =" ++
        "> size(.narrow) * 2,\n        .narrow => 4,\n    };\n}\n";

    const unguarded = "const Kind = enum { branch, loop };\n\nfn scan(comptime kind: Kind, depth" ++
        ": u32) u32 {\n    return switch (depth) {\n        0 => @backingInt(kind),\n        els" ++
        "e => scan(.branch, depth - 1),\n    };\n}\n";

    try testing.expect_quiet(@This(), .zig, guarded);
    try expect_count(.zig, unguarded, 1);
}

test "a call in a comptime scope runs only at compile time" {
    const scoped = "fn table(n: u32) u32 {\n    if (n == 0) return 1;\n\n    return n * table(n " ++
        "- 1);\n}\n\nfn count(n: u32) u32 {\n    if (n == 0) return 0;\n\n    return count(n - 1" ++
        ") + 1;\n}\n\nconst Holder = struct {\n    limit: u32 = table(4),\n};\n\nconst value = t" ++
        "able(5);\n\npub fn first() u32 {\n    return comptime blk: {\n        break :blk count(" ++
        "3);\n    };\n}\n\npub fn second() u32 {\n    return comptime (count(3) + 1);\n}\n\npub " ++
        "fn third() u32 {\n    var buffer: [table(3)]u8 = undefined;\n\n    buffer[0] = 1;\n\n  " ++
        "  return buffer[0];\n}\n\npub fn fourth(buffer: [table(2)]u8) u8 {\n    return buffer[0" ++
        "];\n}\n";

    const member_scoped = "const Walker = struct {\n    fn walk(n: u32) u32 {\n" ++
        "        if (n == 0) return 0;\n\n        return Walker.walk(n - 1);\n    }\n};\n\n" ++
        "const value = Walker.walk(3);\n";

    try testing.expect_quiet(@This(), .zig, scoped);
    try testing.expect_quiet(@This(), .zig, member_scoped);
}

test "a function taken as a value or called in a test still reports" {
    const pointer = "fn table(n: u32) u32 {\n    if (n == 0) return 1;\n\n" ++
        "    return n * table(n - 1);\n}\n\nconst pointer = &table;\n";

    const tested = "fn table(n: u32) u32 {\n    if (n == 0) return 1;\n\n" ++
        "    return n * table(n - 1);\n}\n\ntest {\n    _ = table(3);\n}\n";

    try expect_count(.zig, pointer, 1);
    try expect_count(.zig, tested, 1);
}

test "a call through the enclosing class name closes a cycle" {
    const class_name = "class A:\n    def run(self):\n        return A.run(self)\n\n\n" ++
        "class Node:\n    @staticmethod\n    def helper(x):\n        return Node.helper(x)\n";

    try expect_count(.python, class_name, 2);
}

test "a zig method call whose argument count cannot match its enclosing function closes no cycle" {
    const deflate = "pub const huffman = struct {\n    pub fn compress(comptime container: u8, r" ++
        "eader: u32, writer: u32) void {\n        var c = huffman.compressor(container, writer);" ++
        "\n\n        c.compress(reader);\n    }\n\n    pub fn Compressor(comptime container: u8)" ++
        " type {\n        return SimpleCompressor(container);\n    }\n\n    pub fn compressor(\n" ++
        "        comptime container: u8,\n        writer: u32,\n    ) huffman.Compressor(contain" ++
        "er) {\n        return huffman.Compressor(container).init(writer);\n    }\n};\n";

    const real_cycle = "pub const S = struct {\n    pub fn step(n: u32) u32 {\n        if (n == " ++
        "0) return 0;\n\n        return S.step(n - 1);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, deflate);
    try expect_count(.zig, real_cycle, 1);
}

test "a python loop or comprehension over a typed collection resolves element calls" {
    const list_loop = "class Node:\n    kids: list[Node]\n\n    def walk(self) -> int:\n" ++
        "        total = 0\n        for kid in self.kids:\n            total += kid.walk()\n" ++
        "        return total\n";

    const comprehension = "class Node:\n    kids: list[Node] | None\n\n    def walk(self) -> int" ++
        ":\n        return sum(kid.walk() for kid in self.kids or [])\n";

    const enumerated = "class Node:\n    kids: tuple[Node, ...]\n\n    def walk(self) -> int:\n " ++
        "       total = 0\n        for _, kid in enumerate(self.kids):\n            total += kid" ++
        ".walk()\n        return total\n";

    const mapping = "class Node:\n    by_name: dict[str, Node]\n\n    def values_walk(self) -> i" ++
        "nt:\n        return sum(kid.walk() for kid in self.by_name.values())\n\n    def walk(se" ++
        "lf) -> int:\n        return sum(kid.values_walk() for _, kid in self.by_name.items())\n";

    const quiet_other = "class Other:\n    def walk(self) -> int:\n        return 0\n\n\n" ++
        "class Node:\n    kids: list[Other]\n    by_name: dict[str, Node]\n\n" ++
        "    def walk(self) -> int:\n        for key in self.by_name:\n" ++
        "            key.walk()\n        return sum(kid.walk() for kid in self.kids)\n";

    try expect_count(.python, list_loop, 1);
    try expect_count(.python, comprehension, 1);
    try expect_count(.python, enumerated, 1);
    try expect_count(.python, mapping, 2);
    try testing.expect_quiet(@This(), .python, quiet_other);
}

test "a python forward reference or optional annotation resolves field and parameter types" {
    const quoted_field = "class Node:\n    kid: \"Node | None\"\n\n    def walk(self) -> int:\n " ++
        "       if self.kid is None:\n            return 0\n        return 1 + self.kid.walk()\n";

    const optional_field = "from typing import Optional\n\n\nclass Node:\n    kid: Optional[\"No" ++
        "de\"]\n\n    def walk(self) -> int:\n        if self.kid is None:\n            return 0" ++
        "\n        return 1 + self.kid.walk()\n";

    const quoted_parameter = "class Node:\n    def walk(self, kid: \"Node\") -> int:\n" ++
        "        return kid.walk(kid)\n";

    const quiet_non_match = "from typing import Callable, Literal\n\n\nclass Other:\n    def wal" ++
        "k(self) -> int:\n        return 0\n\n\nclass Node:\n    other: \"Other\"\n    tag: Lite" ++
        "ral[\"Node\"]\n    mixed: \"Node\" | \"Other\"\n    callback: Callable[[Node], None]\n" ++
        "\n    def walk(self) -> int:\n        self.tag.walk()\n        self.mixed.walk()\n     " ++
        "   return self.other.walk()\n";

    try expect_count(.python, quoted_field, 1);
    try expect_count(.python, optional_field, 1);
    try expect_count(.python, quoted_parameter, 1);
    try testing.expect_quiet(@This(), .python, quiet_non_match);
}

test "a django self relation closes forward and reverse cycles" {
    const forward = "class Category(models.Model):\n" ++
        "    parent = models.ForeignKey('self', null=True, on_delete=models.CASCADE)\n\n" ++
        "    def path(self) -> list[str]:\n        if self.parent is None:\n" ++
        "            return [self.name]\n        return self.parent.path() + [self.name]\n";

    const reverse_named = "class Category(models.Model):\n    parent = models.ForeignKey(\n     " ++
        "   'self',\n        null=True,\n        on_delete=models.CASCADE,\n        related_name" ++
        "='children',\n    )\n\n    def descendants(self):\n        result = []\n        for chi" ++
        "ld in self.children.all():\n            result.extend(child.descendants())\n        ret" ++
        "urn result\n";

    const reverse_default = "class Category(models.Model):\n    parent = models.ForeignKey('Cate" ++
        "gory', null=True, on_delete=models.CASCADE)\n\n    def descendants(self):\n        for " ++
        "child in self.category_set.filter(active=True):\n            child.descendants()\n";

    const one_to_one = "class Node(models.Model):\n    prev = models.OneToOneField(to='self', re" ++
        "lated_name='next_node')\n\n    def walk(self):\n        return self.next_node.walk()\n";

    const quiet_other = "class Other(models.Model):\n    def path(self):\n        return []\n\n" ++
        "\nclass Category(models.Model):\n    parent = models.ForeignKey('Other', related_name='" ++
        "+')\n\n    def path(self):\n        for child in self.category_set.all():\n            " ++
        "child.path()\n        return self.parent.path()\n";

    try expect_count(.python, forward, 1);
    try expect_count(.python, reverse_named, 1);
    try expect_count(.python, reverse_default, 1);
    try expect_count(.python, one_to_one, 1);
    try testing.expect_quiet(@This(), .python, quiet_other);
}

test "a python property read or setter write closes a cycle" {
    const django_property = "class Category(models.Model):\n    parent = models.ForeignKey('self" ++
        "', null=True, on_delete=models.CASCADE)\n\n    @property\n    def top_level_parent(self" ++
        "):\n        if self.parent is None:\n            return self\n        return self.paren" ++
        "t.top_level_parent\n";

    const direct_getter = "class Node:\n    @property\n    def name(self):\n" ++
        "        return self.name\n";

    const cached_getter = "import functools\n\n\nclass Node:\n    parent: \"Node | None\"\n\n" ++
        "    @functools.cached_property\n    def root(self):\n" ++
        "        return self.parent.root if self.parent else self\n";

    const setter_self = "class Node:\n    @property\n    def name(self):\n        return self._n" ++
        "ame\n\n    @name.setter\n    def name(self, value):\n        self.name = value\n";

    const mutual_property = "class Node:\n    @property\n    def total(self):\n        return se" ++
        "lf.compute()\n\n    def compute(self):\n        return self.total\n";

    const quiet_property = "class Node:\n    @property\n    def name(self):\n        _ = Node.na" ++
        "me\n        return self._name\n\n    @name.setter\n    def name(self, value):\n        " ++
        "del self.name\n        self.name[0] = value\n        self._name = value\n";

    try expect_count(.python, django_property, 1);
    try expect_count(.python, direct_getter, 1);
    try expect_count(.python, cached_getter, 1);
    try expect_count(.python, setter_self, 1);
    try expect_count(.python, mutual_property, 2);
    try testing.expect_quiet(@This(), .python, quiet_property);
}

test "a python type call dunder class or function alias closes a cycle" {
    const type_self = "class Node:\n    def walk(self, n: int) -> int:\n        if n == 0:\n    " ++
        "        return 0\n        return type(self).walk(self, n - 1)\n";

    const dunder_class = "class Node:\n    def walk(self, n: int) -> int:\n        if n == 0:\n " ++
        "           return 0\n        return self.__class__.walk(self, n - 1)\n";

    const local_alias = "def walk(n: int) -> int:\n    if n == 0:\n        return 0\n" ++
        "    run = walk\n    return run(n - 1)\n";

    const module_alias = "def walk(n: int) -> int:\n    if n == 0:\n        return 0\n" ++
        "    return again(n - 1)\n\n\nagain = walk\n";

    const method_alias = "class Node:\n    def walk(self, n: int) -> int:\n        if n == 0:\n " ++
        "           return 0\n        run = self.walk\n        return run(n - 1)\n";

    const quiet_alias = "def helper(n: int) -> int:\n    return n\n\n\nclass Other:\n    def wal" ++
        "k(self, n: int) -> int:\n        return n\n\n\ndef walk(n: int, other: Other) -> int:\n" ++
        "    run = helper\n    return run(n) + type(other).walk(other, n)\n";

    try expect_count(.python, type_self, 1);
    try expect_count(.python, dunder_class, 1);
    try expect_count(.python, local_alias, 1);
    try expect_count(.python, module_alias, 1);
    try expect_count(.python, method_alias, 1);
    try testing.expect_quiet(@This(), .python, quiet_alias);
}

test "a python higher order builtin callback closes a cycle" {
    const mapped = "def walk(node):\n    return list(map(walk, node.kids))\n";
    const filtered = "def walk(node):\n    return list(filter(walk, node.kids))\n";
    const reduced = "from functools import reduce\n\n\ndef walk(node):\n" ++
        "    return reduce(walk, node.kids)\n";
    const keyed = "def walk(node):\n    return sorted(node.kids, key=walk)\n";
    const keyed_max = "def walk(node):\n    return max(node.kids, key=walk)\n";
    const list_sort = "def walk(node):\n    node.kids.sort(key=walk)\n";
    const mutual = "def walk(node):\n    return list(map(helper, node.kids))\n\n\n" ++
        "def helper(node):\n    return walk(node)\n";

    const quiet_builtin = "def other(node):\n    return node\n\n\ndef map(fn, items):\n    retur" ++
        "n items\n\n\ndef walk(node):\n    _ = sorted(node.kids, key=other)\n    return map(walk" ++
        ", node.kids)\n";

    try expect_count(.python, mapped, 1);
    try expect_count(.python, filtered, 1);
    try expect_count(.python, reduced, 1);
    try expect_count(.python, keyed, 1);
    try expect_count(.python, keyed_max, 1);
    try expect_count(.python, list_sort, 1);
    try expect_count(.python, mutual, 2);
    try testing.expect_quiet(@This(), .python, quiet_builtin);
}

test "a python self attribute initialized from a typed parameter or annotation closes a cycle" {
    const from_parameter = "class Node:\n    def __init__(self, kid: Node | None):\n        self" ++
        ".kid = kid\n\n    def walk(self) -> int:\n        if self.kid is None:\n            ret" ++
        "urn 0\n        return 1 + self.kid.walk()\n";

    const annotated_init = "class Node:\n    def __init__(self):\n" ++
        "        self.kids: list[Node] = []\n\n    def walk(self) -> int:\n" ++
        "        return sum(kid.walk() for kid in self.kids)\n";

    const quiet_init = "class Other:\n    def walk(self) -> int:\n        return 0\n\n\nclass No" ++
        "de:\n    def __init__(self, other: Other, raw):\n        self.other = other\n        se" ++
        "lf.raw = raw\n\n    def walk(self) -> int:\n        self.raw.walk()\n        return sel" ++
        "f.other.walk()\n";

    try expect_count(.python, from_parameter, 1);
    try expect_count(.python, annotated_init, 1);
    try testing.expect_quiet(@This(), .python, quiet_init);
}

test "a zig switch capture of a tagged union payload closes a cycle" {
    const direct_payload = "const Node = union(enum) {\n    leaf: u32,\n    branch: *Node,\n\n" ++
        "    fn sum(self: *const Node) u32 {\n        return switch (self.*) {\n" ++
        "            .leaf => |value| value,\n" ++
        "            .branch => |branch| branch.sum(),\n        };\n    }\n};\n";

    const struct_payload = "const Node = union(enum) {\n    leaf: u32,\n    branch: struct { lef" ++
        "t: *Node, right: *Node },\n\n    fn sum(self: *const Node) u32 {\n        return switch" ++
        " (self.*) {\n            .leaf => |value| value,\n            .branch => |branch| branc" ++
        "h.left.sum() + branch.right.sum(),\n        };\n    }\n};\n";

    const field_union = "const Node = struct {\n    data: union(enum) { leaf: u32, kid: *Node }," ++
        "\n\n    fn sum(self: *const Node) u32 {\n        return switch (self.data) {\n         " ++
        "   .leaf => |value| value,\n            .kid => |kid| kid.sum(),\n        };\n    }\n};" ++
        "\n";

    const quiet_payload = "const Other = struct {\n    fn sum(self: *const Other) u32 {\n       " ++
        " _ = self;\n\n        return 0;\n    }\n};\n\nconst Node = union(enum) {\n    leaf: u32" ++
        ",\n    other: *Other,\n\n    fn sum(self: *const Node) u32 {\n        return switch (se" ++
        "lf.*) {\n            .leaf => |value| value,\n            .other => |other| other.sum()" ++
        ",\n        };\n    }\n};\n";

    try expect_count(.zig, direct_payload, 1);
    try expect_count(.zig, struct_payload, 1);
    try expect_count(.zig, field_union, 1);
    try testing.expect_quiet(@This(), .zig, quiet_payload);
}

test "a zig generic struct field or file struct this type closes a cycle" {
    const generic = "fn ListType(comptime T: type) type {\n    return struct {\n" ++
        "        next: ?*Self,\n        value: T,\n\n        const Self = " ++ "@This();\n\n" ++
        "        fn len(self: *const Self) u32 {\n" ++
        "            const next = self.next orelse return 1;\n\n" ++
        "            return 1 + next.len();\n        }\n    };\n}\n";

    const file_this = "next: ?*@This(),\n\nfn len(self: *const @This()) u32 {\n" ++
        "    const next = self.next orelse return 1;\n\n    return 1 + next.len();\n}\n";

    const quiet_generic = "const Leaf = struct {\n    fn len(self: *const Leaf) u32 {\n" ++
        "        _ = self;\n\n        return 1;\n    }\n};\n\n" ++
        "fn ListType(comptime T: type) type {\n    return struct {\n" ++
        "        leaf: ?*Leaf,\n        value: T,\n\n        const Self = " ++ "@This();\n\n" ++
        "        fn len(self: *const Self) u32 {\n" ++
        "            const leaf = self.leaf orelse return 0;\n\n" ++
        "            return leaf.len();\n        }\n    };\n}\n";

    try expect_count(.zig, generic, 1);
    try expect_count(.zig, file_this, 1);
    try testing.expect_quiet(@This(), .zig, quiet_generic);
}

test "a zig function alias file this call or grouped callee closes a cycle" {
    const container_alias = "const again = walk;\n\nfn walk(n: u32) u32 {\n" ++
        "    if (n == 0) return 0;\n\n    return again(n - 1);\n}\n";

    const address_alias = "fn walk(n: u32) u32 {\n    if (n == 0) return 0;\n\n" ++
        "    const again = &walk;\n\n    return again(n - 1);\n}\n";

    const method_alias = "const Node = struct {\n    fn walk(self: *const Node, n: u32) u32 {\n" ++
        "        if (n == 0) return 0;\n\n        const run = Node.walk;\n\n" ++
        "        return run(self, n - 1);\n    }\n};\n";

    const file_this_call = "fn walk(n: u32) u32 {\n    if (n == 0) return 0;\n\n" ++
        "    return @This().walk(n - 1);\n}\n";

    const grouped_callee = "fn walk(n: u32) u32 {\n    if (n == 0) return 0;\n\n" ++
        "    return (walk)(n - 1);\n}\n";

    const quiet_alias = "fn helper(n: u32) u32 {\n    return n;\n}\n\nconst other = helper;\n\nf" ++
        "n walk(n: u32) u32 {\n    var mutable_fn = &walk;\n    mutable_fn = &helper;\n\n    ret" ++
        "urn other(n) + @This().helper(n) + (helper)(n) + mutable_fn(n);\n}\n";

    try expect_count(.zig, container_alias, 1);
    try expect_count(.zig, address_alias, 1);
    try expect_count(.zig, method_alias, 1);
    try expect_count(.zig, file_this_call, 1);
    try expect_count(.zig, grouped_callee, 1);
    try testing.expect_quiet(@This(), .zig, quiet_alias);
}

test "a python collection constructor does not turn self into the class instance" {
    const quiet = "class Bag:\n    children: list[\"Bag\"]\n\n    def index(self, value):\n     " ++
        "   rows = list(self)\n        _ = rows.index(value)\n        _ = list(self.children).in" ++
        "dex(value)\n        return list(self).index(value)\n\n    def union(self, other):\n    " ++
        "    _ = frozenset(self).union(other)\n        return set(self).union(other)\n\n    def " ++
        "count(self, value):\n        return tuple(self).count(value)\n";

    const iterated = "class Node:\n    children: list[\"Node\"]\n\n    def walk(self):\n" ++
        "        for item in list(self.children):\n            item.walk()\n";

    const indexed = "class Node:\n    children: list[\"Node\"]\n\n    def walk(self):\n" ++
        "        rows = list(self.children)\n        return rows[0].walk()\n";

    const wrapped_set = "class Node:\n    children: list[\"Node\"]\n\n    def walk(self):\n" ++
        "        for item in set(self.children):\n            item.walk()\n";

    const wrapped_tuple = "class Node:\n    children: list[\"Node\"]\n\n    def walk(self):\n" ++
        "        return tuple(self.children)[0].walk()\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, iterated, 1);
    try expect_count(.python, indexed, 1);
    try expect_count(.python, wrapped_set, 1);
    try expect_count(.python, wrapped_tuple, 1);
}

test "nested list and mapping element calls close cycles in zig and python" {
    const zig_nested = "const Node = struct {\n    rows: [][]*Node,\n\n" ++
        "    fn index(node: *const Node) void {\n        node.rows[0][1].index();\n    }\n\n" ++
        "    fn loop(node: *const Node) void {\n        for (node.rows) |row| {\n" ++
        "            for (row) |kid| kid.loop();\n        }\n    }\n};\n";

    const zig_quiet = "const Other = struct {\n    fn walk(self: *const Other) void {\n" ++
        "        _ = self;\n    }\n};\n\nconst Node = struct {\n    rows: [][]*Other,\n\n" ++
        "    fn walk(node: *const Node) void {\n        for (node.rows) |row| {\n" ++
        "            for (row) |kid| kid.walk();\n        }\n    }\n};\n";

    const py_nested = "class Node:\n    kids: list[list[\"Node\"]]\n    by_key: dict[str, list[" ++
        "\"Node\"]]\n\n    def index(self):\n        self.kids[0][1].index()\n\n    def loop(sel" ++
        "f):\n        for row in self.kids:\n            for kid in row:\n                kid.lo" ++
        "op()\n\n    def mapped(self):\n        for row in self.by_key.values():\n            fo" ++
        "r kid in row:\n                kid.mapped()\n\n    def mapped_index(self):\n        sel" ++
        "f.by_key[\"a\"][0].mapped_index()\n";

    const py_quiet = "class Other:\n    def walk(self):\n        pass\n\n\nclass Node:\n    kids" ++
        ": list[list[\"Other\"]]\n\n    def walk(self):\n        self.kids[0][0].walk()\n";

    try expect_count(.zig, zig_nested, 2);
    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try expect_count(.python, py_nested, 4);
    try testing.expect_quiet(@This(), .python, py_quiet);
}

test "a python constructor cycle reports across direct class cls type and helper forms" {
    const direct = "class A:\n    def __init__(self, depth: int):\n        self.kid = A(depth - " ++
        "1) if depth else None\n\n\nclass B:\n    def __new__(cls, depth: int):\n        if dept" ++
        "h == 0:\n            return super().__new__(cls)\n        return cls(depth - 1)\n\n\ncl" ++
        "ass C:\n    def __init__(self, depth: int):\n        if depth:\n            self.kid = " ++
        "type(self)(depth - 1)\n\n\nclass D:\n    def __init__(self, depth: int):\n        if de" ++
        "pth:\n            self.kid = self.__class__(depth - 1)\n";

    const indirect = "def build(depth: int):\n    return A(depth)\n\n\nclass A:\n    def __init_" ++
        "_(self, depth: int):\n        if depth:\n            self.kid = build(depth - 1)\n\n\nc" ++
        "lass B:\n    def __init__(self, depth: int):\n        if depth:\n            self.kid =" ++
        " B.make(depth - 1)\n\n    @classmethod\n    def make(cls, depth: int):\n        return " ++
        "cls(depth)\n";

    const quiet = "class Base:\n    def __init__(self, value: int):\n        self.value = value" ++
        "\n\n\nclass Sub(Base):\n    def __init__(self, value: int):\n        self.base = Base(v" ++
        "alue)\n\n\ndef make():\n    return Sub(1)\n";

    try expect_count(.python, direct, 4);
    try expect_count(.python, indirect, 4);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "python isinstance and match patterns narrow receiver types" {
    const narrowed = "class Other:\n    def walk(self):\n        return 0\n\n\nclass Node:\n    " ++
        "def if_branch(self):\n        for kid in self.kids:\n            if isinstance(kid, Nod" ++
        "e):\n                kid.if_branch()\n\n    def guard_continue(self):\n        for kid " ++
        "in self.kids:\n            if not isinstance(kid, Node):\n                continue\n   " ++
        "         kid.guard_continue()\n\n    def asserted(self, kid: object):\n        assert i" ++
        "sinstance(kid, Node)\n        kid.asserted(kid)\n\n    def short_and(self, kid):\n     " ++
        "   return isinstance(kid, Node) and kid.short_and(kid)\n\n    def tuple_check(self, kid" ++
        "):\n        if isinstance(kid, (Other, Node)):\n            kid.tuple_check(kid)\n\n   " ++
        " def matched(self, kid):\n        match kid:\n            case Node():\n               " ++
        " kid.matched(kid)\n\n    def matched_as(self, kid):\n        match kid:\n            ca" ++
        "se Node() as found:\n                found.matched_as(found)\n";

    const quiet = "class Node:\n    def negated(self, kid):\n" ++
        "        if not isinstance(kid, Node):\n            kid.negated(kid)\n\n" ++
        "    def reassigned(self, kid, other):\n        if isinstance(kid, Node):\n" ++
        "            kid = other\n            kid.reassigned(kid, other)\n";

    try expect_count(.python, narrowed, 7);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "python inheritance super coroutines wrapped callbacks and rebound recursion" {
    const inherited = "class Base:\n    def walk(self):\n        return self.step()\n\n" ++
        "    def step(self):\n        return 0\n\n\nclass Held(Base):\n" ++
        "    def step(self):\n        return self.walk()\n";

    const via_super = "class Base:\n    def walk(self):\n        return self.step()\n\n" ++
        "    def step(self):\n        return 0\n\n\nclass Held(Base):\n" ++
        "    def step(self):\n        return super().walk()\n\n\nclass Deep(Base):\n" ++
        "    def step(self):\n        return super(Deep, self).walk()\n";

    const quiet_super = "class Base:\n    def walk(self):\n        return 1\n\n\n" ++
        "class Held(Base):\n    def walk(self):\n        return 1 + super().walk()\n";

    const quiet_coro = "class Held:\n    async def start(self) -> \"Held\":\n        return self" ++
        "\n\n    def __await__(self):\n        return self.start().__await__()\n\n    def close(" ++
        "self):\n        return self.start().close()\n";

    const awaited = "class Held:\n    async def start(self) -> \"Held\":\n        return self\n" ++
        "\n    async def run(self):\n        return (await self.start()).run()\n";

    const quiet_wrap = "def if_else(fn, flag):\n    if flag:\n        original = fn\n        def" ++
        " wrap_a(value):\n            return original(value)\n        fn = wrap_a\n    else:\n  " ++
        "      original = fn\n        def wrap_b(value):\n            return original(value)\n  " ++
        "      fn = wrap_b\n    return fn\n\n\ndef redef(add, flag):\n    if flag:\n        _add" ++
        " = add\n        def add(value):\n            return _add(value)\n    else:\n        _ad" ++
        "d = add\n        def add(value):\n            return _add(value)\n    return add\n";

    const cycle_wrap = "def install(fn, flag):\n    if flag:\n        def wrap(value):\n" ++
        "            return wrap(value)\n        fn = wrap\n    return fn\n\n\n" ++
        "def two_ifs(fn, a, b):\n    if a:\n        original = fn\n        def wrap_a(value):\n" ++
        "            return original(value)\n        fn = wrap_a\n    if b:\n        original = " ++
        "fn\n        def wrap_b(value):\n            return original(value)\n        fn = wrap_b" ++
        "\n    return fn\n\n\ndef chained(fn):\n    original = fn\n    def wrap_a(value):\n     " ++
        "   return original(value)\n    fn = wrap_a\n    original = fn\n    def wrap_b(value):\n" ++
        "        return original(value)\n    fn = wrap_b\n    return fn\n";

    const rebound = "def clear_none(root):\n    def visit(node):\n        for kid in node.kids:" ++
        "\n            visit(kid)\n    visit(root)\n    visit = None\n\n\ndef clear_del(root):\n" ++
        "    def visit(node):\n        for kid in node.kids:\n            visit(kid)\n    visit(" ++
        "root)\n    del visit\n\n\ndef wrapped(node):\n    return wrapped(node)\n\nwrapped = cac" ++
        "he(wrapped)\n";

    const generic_alias = "class Node:\n    kid: \"Node[int]\"\n\n    def walk(self):\n" ++
        "        return self.kid.walk()\n\n    def via_alias(self):\n" ++
        "        return self.kid.step()\n\n    step = via_alias\n";

    try expect_count(.python, inherited, 2);
    try expect_count(.python, via_super, 3);
    try testing.expect_quiet(@This(), .python, quiet_super);
    try testing.expect_quiet(@This(), .python, quiet_coro);
    try expect_count(.python, awaited, 1);
    try testing.expect_quiet(@This(), .python, quiet_wrap);
    try expect_count(.python, cycle_wrap, 3);
    try expect_count(.python, rebound, 3);
    try expect_count(.python, generic_alias, 2);
}

test "zig array list and hash map element calls close cycles" {
    const lists = "const std = @import(\"std\");\nconst ArrayList = std.ArrayList;\n\nconst Node" ++
        " = struct {\n    a: std.ArrayList(Node),\n    b: std.ArrayListUnmanaged(Node),\n    c: " ++
        "std.array_list.Managed(Node),\n    d: ArrayList(Node),\n\n    fn loop(self: *Node) void" ++
        " {\n        for (self.a.items) |*kid| kid.loop();\n    }\n\n    fn indexed(self: *Node)" ++
        " void {\n        self.b.items[0].indexed();\n    }\n\n    fn popped(self: *Node) void {" ++
        "\n        if (self.c.pop()) |kid| kid.popped();\n    }\n\n    fn last(self: *Node) void" ++
        " {\n        self.d.getLast().last();\n    }\n};\n";

    const maps = "const std = @import(\"std\");\n\nconst Node = struct {\n    a: std.AutoHashMap" ++
        "(u32, *Node),\n    b: std.StringHashMapUnmanaged(*Node),\n\n    fn lookup(self: *Node, " ++
        "key: u32) void {\n        if (self.a.get(key)) |kid| kid.lookup(key);\n    }\n\n    fn " ++
        "vals(self: *Node) void {\n        var it = self.a.valueIterator();\n        while (it.n" ++
        "ext()) |val| val.*.vals();\n    }\n\n    fn entries(self: *Node) void {\n        var it" ++
        " = self.b.iterator();\n        while (it.next()) |entry| entry.value_ptr.*.entries();\n" ++
        "    }\n};\n";

    const quiet = "const std = @import(\"std\");\n\nconst Other = struct {\n    fn walk(self: *c" ++
        "onst Other) void {\n        _ = self;\n    }\n};\n\nconst Node = struct {\n    kids: st" ++
        "d.ArrayList(Other),\n    by_id: std.AutoHashMap(u32, *Other),\n\n    fn walk(self: *Nod" ++
        "e, key: u32) void {\n        for (self.kids.items) |*kid| kid.walk();\n        if (self" ++
        ".by_id.get(key)) |kid| kid.walk();\n    }\n};\n";

    try expect_count(.zig, lists, 4);
    try expect_count(.zig, maps, 3);
    try testing.expect_quiet(@This(), .zig, quiet);
    const forms = "const std = @import(\"std\");\nconst Kind = enum { a, b };\n\nconst Node = st" ++
        "ruct {\n    next: ?*Node = null,\n    const empty = Node{ .next = null };\n\n    fn fir" ++
        "st(self: *const Node) *const Node {\n        return self;\n    }\n\n    fn via_if(node:" ++
        " *const Node, flag: bool) void {\n        const next = if (flag) node else node.first()" ++
        ";\n        next.via_if(flag);\n    }\n\n    fn via_switch(node: *const Node, kind: Kind" ++
        ") void {\n        const next = switch (kind) { .a => node, .b => node.first() };\n     " ++
        "   next.via_switch(kind);\n    }\n\n    fn via_block(node: *const Node) void {\n       " ++
        " const next = found: { break :found node.first(); };\n        next.via_block();\n    }" ++
        "\n\n    fn via_create(self: *Node, allocator: std.mem.Allocator) !void {\n        _ = s" ++
        "elf;\n        const next = try allocator.create(Node);\n        try next.via_create(all" ++
        "ocator);\n    }\n\n    fn via_catch(self: *Node, allocator: std.mem.Allocator) void {\n" ++
        "        _ = self;\n        const next = allocator.create(Node) catch return;\n        n" ++
        "ext.via_catch(allocator);\n    }\n\n    fn via_cast(self: *Node, raw: *anyopaque) void " ++
        "{\n        _ = self;\n        const next = @as(*Node, @ptrCast(raw));\n        next.via" ++
        "_cast(raw);\n    }\n\n    fn via_destructure(node: *const Node) void {\n        const n" ++
        "ext, const size = .{ node.next.?, 1 };\n        _ = size;\n        next.via_destructure" ++
        "();\n    }\n\n    fn via_empty(node: *const Node) void {\n        _ = node;\n        No" ++
        "de.empty.via_empty();\n    }\n\n    fn via_tuple_for(node: *const Node) void {\n       " ++
        " inline for (.{ node.next.?, node }) |kid| kid.via_tuple_for();\n    }\n\n    fn via_ar" ++
        "ray_for(node: *const Node) void {\n        for ([_]*const Node{ node.next.? }) |kid| ki" ++
        "d.via_array_for();\n    }\n};\n";

    const quiet_forms = "const std = @import(\"std\");\n\nconst Other = struct {\n    const empt" ++
        "y = Other{};\n    fn walk(self: *const Other) void {\n        _ = self;\n    }\n};\n\nc" ++
        "onst Node = struct {\n    other: *const Other,\n\n    fn walk(self: *const Node, flag: " ++
        "bool, allocator: std.mem.Allocator) !void {\n        const a = if (flag) self.other els" ++
        "e &Other.empty;\n        a.walk();\n        const b = try allocator.create(Other);\n   " ++
        "     b.walk();\n        Other.empty.walk();\n    }\n};\n";

    try expect_count(.zig, forms, 10);
    try testing.expect_quiet(@This(), .zig, quiet_forms);
}

test "zig const struct and array table cycles report while acyclic tables stay quiet" {
    const direct_struct = "const Handlers = struct {\n    walk: *const fn (u32) u32,\n};\nconst " ++
        "handlers = Handlers{ .walk = walk };\n\nfn walk(n: u32) u32 {\n    if (n == 0) return 0" ++
        ";\n    return handlers.walk(n - 1);\n}\n";

    const direct_anon = "const anonymous = .{ .go = go };\n\nfn go(n: u32) u32 {\n    if (n == 0" ++
        ") return 0;\n    return anonymous.go(n - 1);\n}\n";

    const direct_array = "const table = [_]*const fn (u32) u32{step};\n\nfn step(n: u32) u32 {\n" ++
        "    if (n == 0) return 0;\n    return table[0](n - 1);\n}\n";

    const direct_tuple = "const tuple = .{step};\n\nfn step(n: u32) u32 {\n    if (n == 0) retur" ++
        "n 0;\n    return tuple[0](n - 1);\n}\n";

    const dynamic_index = "const table = [_]*const fn (usize, u32) u32{ step, leaf };\n\nfn leaf" ++
        "(_: usize, n: u32) u32 {\n    return n;\n}\n\nfn step(i: usize, n: u32) u32 {\n    if (" ++
        "n == 0) return 0;\n    return table[i](i, n - 1);\n}\n";

    const indirect = "const table = [_]*const fn (u32) u32{ a, b };\n\nfn a(n: u32) u32 {\n    i" ++
        "f (n == 0) return 0;\n    return table[1](n - 1);\n}\n\nfn b(n: u32) u32 {\n    if (n =" ++
        "= 0) return 0;\n    return table[0](n - 1);\n}\n";

    const quiet = "const Handlers = struct {\n    walk: *const fn (u32) u32,\n};\nconst handlers" ++
        " = Handlers{ .walk = leaf };\nconst table = [_]*const fn (u32) u32{ a, leaf };\n\nfn le" ++
        "af(n: u32) u32 {\n    return n;\n}\n\nfn a(n: u32) u32 {\n    return handlers.walk(n) +" ++
        " table[1](n);\n}\n";

    try expect_count(.zig, direct_struct, 1);
    try expect_count(.zig, direct_anon, 1);
    try expect_count(.zig, direct_array, 1);
    try expect_count(.zig, direct_tuple, 1);
    try expect_count(.zig, dynamic_index, 1);
    try expect_count(.zig, indirect, 2);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a python loop call reaches a def later in the same loop body" {
    const for_loop = "def f(n):\n    for i in range(n):\n        if i:\n" ++
        "            g(i)\n\n        def g(m):\n            return f(m)\n";

    const while_loop = "def f(n):\n    i = 0\n    while i < n:\n        if i:\n" ++
        "            g(i)\n\n        def g(m):\n            return f(m)\n        i += 1\n";

    const loop_rebinds_outer = "def f(n):\n    def g(m):\n        return m\n\n" ++
        "    for i in range(n):\n        g(i)\n\n        def g(m):\n" ++
        "            return f(m)\n";

    const quiet_header = "def f(n):\n    for x in g(n):\n        def g(m):\n" ++
        "            return f(m)\n";

    const quiet_overwritten = "def f(n):\n    for i in range(n):\n        def g(m):\n" ++
        "            return m\n        g(i)\n        def g(m):\n            return f(m)\n";

    try expect_count(.python, for_loop, 2);
    try expect_count(.python, while_loop, 2);
    try expect_count(.python, loop_rebinds_outer, 2);
    try testing.expect_quiet(@This(), .python, quiet_header);
    try testing.expect_quiet(@This(), .python, quiet_overwritten);
}

test "a python call to a name defined twice after it follows live definitions" {
    const second_cycles = "def f(n):\n    return g(n)\n\n\ndef g(n):\n    return n\n\n\n" ++
        "def g(n):\n    return f(n - 1)\n";

    const overwritten_first = "def f(n):\n    return g(n)\n\n\ndef g(n):\n" ++
        "    return f(n - 1)\n\n\ndef g(n):\n    return n\n";

    const else_cycles = "def f(n, flag):\n    return g(n)\n\n\nif flag:\n" ++
        "    def g(n):\n        return n\nelse:\n    def g(n):\n        return f(n - 1, flag)\n";

    const if_cycles = "def f(n, flag):\n    return g(n)\n\n\nif flag:\n" ++
        "    def g(n):\n        return f(n - 1, flag)\nelse:\n    def g(n):\n        return n\n";

    const conditional_override = "def f(n, flag):\n    return g(n)\n\n\ndef g(n):\n" ++
        "    return f(n - 1, flag)\n\n\nif flag:\n    def g(n):\n        return n\n";

    const unconditional_after_if = "def f(n, flag):\n    return g(n)\n\n\nif flag:\n" ++
        "    def g(n):\n        return f(n - 1, flag)\n\n\ndef g(n):\n    return n\n";

    try testing.expect_anchors(@This(), .python, second_cycles, &.{ .{ 1, 1 }, .{ 9, 1 } });
    try testing.expect_quiet(@This(), .python, overwritten_first);
    try testing.expect_anchors(@This(), .python, else_cycles, &.{ .{ 1, 1 }, .{ 9, 5 } });
    try testing.expect_anchors(@This(), .python, if_cycles, &.{ .{ 1, 1 }, .{ 6, 5 } });
    try testing.expect_anchors(@This(), .python, conditional_override, &.{ .{ 1, 1 }, .{ 5, 1 } });
    try testing.expect_quiet(@This(), .python, unconditional_after_if);
}

test "python functools partial reports recursion when invoked" {
    const qualified = "import functools\n\n\ndef by_partial(n):\n    if n == 0:\n" ++
        "        return 0\n\n    g = functools.partial(by_partial, n - 1)\n    return g()\n";

    const bare_imported = "from functools import partial\n\n\ndef by_bare_partial(n):\n" ++
        "    if n == 0:\n        return 0\n\n    return partial(by_bare_partial, n - 1)()\n";

    const aliased_import = "import functools as ft\nfrom functools import partial as p\n\n\n" ++
        "def a(n):\n    if n == 0:\n        return 0\n\n    return ft.partial(b, n - 1)()\n\n\n" ++
        "def b(n):\n    return p(a, n - 1)()\n";

    const method_partial = "from functools import partial\n\n\nclass Node:\n" ++
        "    def walk(self, n):\n        if n == 0:\n            return 0\n\n" ++
        "        return partial(self.walk, n - 1)()\n";

    const quiet_uncalled = "import functools\n\n\ndef make_step(n):\n" ++
        "    return functools.partial(make_step, n - 1)\n";

    const quiet_foreign = "from other import partial\n\n\ndef step(n):\n" ++
        "    return partial(step, n - 1)()\n";

    const quiet_shadowed = "def partial(fn, arg):\n    return lambda: arg\n\n\n" ++
        "def step(n):\n    return partial(step, n - 1)()\n";

    try expect_count(.python, qualified, 1);
    try expect_count(.python, bare_imported, 1);
    try expect_count(.python, aliased_import, 2);
    try expect_count(.python, method_partial, 1);
    try testing.expect_quiet(@This(), .python, quiet_uncalled);
    try testing.expect_quiet(@This(), .python, quiet_foreign);
    try testing.expect_quiet(@This(), .python, quiet_shadowed);
}

test "python getattr with a literal name resolves method calls and properties" {
    const direct = "class Node:\n    def by_getattr(self, n):\n        if n == 0:\n" ++
        "            return 0\n\n        return getattr(self, \"by_getattr\")(n - 1)\n";

    const with_default = "class Node:\n    def by_getattr_default(self, n):\n" ++
        "        if n == 0:\n            return 0\n\n" ++
        "        return getattr(self, \"by_getattr_default\", None)(n - 1)\n";

    const through_alias = "import builtins\n\n\nclass Node:\n    def walk(self, n):\n" ++
        "        if n == 0:\n            return 0\n\n" ++
        "        fn = builtins.getattr(self, \"walk\")\n        return fn(n - 1)\n";

    const property_getter = "class Node:\n    @property\n    def value(self):\n" ++
        "        return getattr(self, \"value\")\n";

    const quiet_dynamic = "class Node:\n    def walk(self, name, n):\n" ++
        "        return getattr(self, name)(n - 1)\n";

    const quiet_uncalled = "class Node:\n    def walk(self, n):\n" ++
        "        return getattr(self, \"walk\")\n";

    const quiet_shadowed = "def getattr(obj, name):\n    return lambda x: x\n\n\n" ++
        "class Node:\n    def walk(self, n):\n        return getattr(self, \"walk\")(n - 1)\n";

    try expect_count(.python, direct, 1);
    try expect_count(.python, with_default, 1);
    try expect_count(.python, through_alias, 1);
    try expect_count(.python, property_getter, 1);
    try testing.expect_quiet(@This(), .python, quiet_dynamic);
    try testing.expect_quiet(@This(), .python, quiet_uncalled);
    try testing.expect_quiet(@This(), .python, quiet_shadowed);
}

const narrowing_mentions_max: u32 = 512;

const narrowing_program_head =
    \\class {s}:
    \\    kid = None
    \\
    \\    def walk(self, first, second, flag):
    \\
;

const narrowing_rounds: u32 = 48;

const narrowing_statements = [_][]const u8{
    "assert flag and isinstance(first, B)",
    "assert isinstance((first), A), flag",
    "assert isinstance(first, (A, B))",
    "assert isinstance(second, A)",
    "assert isinstance(self.kid, B)",
    "del first",
    "first += flag",
    "first = flag",
    "first, (second, *self.kid) = flag",
    "first.walk(second, first, flag)",
    "first: A = flag",
    "for first in flag: pass",
    "for flag in second: first = flag",
    "if flag: assert isinstance(first, A)",
    "if flag: first.walk(second, first, flag)",
    "if flag:\n            first.walk(second, first, flag)\n            first = flag\n" ++
        "            assert isinstance(first, B)\n            first.walk(second, first, flag)",
    "if not isinstance(first, A): return",
    "if not isinstance(first, B) or flag: raise flag",
    "if not isinstance(second, B): second = flag",
    "if not isinstance(self.kid, A): return",
    "match flag:\n            case first: pass",
    "match flag:\n            case [1, *second]: pass",
    "match flag:\n            case {1: 2, **first}: pass",
    "print((second := flag))",
    "second.walk(first, second, flag)",
    "self.kid = flag",
    "self.kid.walk(first, second, flag)",
    "try: pass\n        except flag as first: pass",
    "with flag as (first, self.kid): pass",
    "with flag as second: pass",
};

const narrowing_statements_max: u32 = 24;
const NarrowingCounts = std.EnumArray(std.meta.Tag(PythonNarrowOutcome), u32);

test "a narrowing found through the mentions agrees with a walk over the block" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);

    for ([_]u32{ 0, 1, narrowing_mentions_max }) |mentions_max| {
        var counts: NarrowingCounts = .initFill(0);

        for (0..narrowing_rounds) |_| {
            try narrowing_agrees(random.random(), mentions_max, &counts);
        }

        for (counts.values) |count| try std.testing.expect(count >= narrowing_rounds);
    }
}

fn narrowing_agrees(random: std.Random, mentions_max: u32, counts: *NarrowingCounts) !void {
    assert(mentions_max <= narrowing_mentions_max);
    assert(counts.values.len > 0);

    const gpa = std.testing.allocator;
    const source = try narrowing_source(gpa, random);
    defer gpa.free(source);

    errdefer std.debug.print("{s}\n", .{source});

    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var extra: ExtraGraph = .{};
    var mentioned: [narrowing_mentions_max]Mentions.Mention = undefined;
    var mentions: Mentions = .{ .rows = mentioned[0..mentions_max] };
    var tables: PythonTables = .{ .mentions = &mentions, .source = context.source };

    python_edges_collect(context, &tables, &extra);

    try std.testing.expectEqual(mentions_max == narrowing_mentions_max, mentions.prepare(context));

    for (0..context.front.node_count()) |index| {
        const target = context.view(@intCast(index)).python;

        switch (target.kind()) {
            .attribute, .name_node => {},
            else => continue,
        }

        var child = target;

        for (0..frame_depth_max) |_| {
            const parent = child.parent() orelse break;

            if (parent.kind() == .block) {
                const step: PythonNarrowStep = .{
                    .child = child,
                    .parent = parent,
                    .target = target,
                };
                const walked = python_block_walk(context, &tables, &step);
                const found = python_block_narrowing(context, &tables, &step);

                try std.testing.expectEqual(
                    std.meta.activeTag(walked),
                    std.meta.activeTag(found),
                );

                if (walked == .found) {
                    try std.testing.expectEqualSlices(
                        u16,
                        walked.found.classes[0..walked.found.count],
                        found.found.classes[0..found.found.count],
                    );
                }

                counts.getPtr(walked).* += 1;
            }

            child = parent;
        }
    }
}

fn narrowing_source(gpa: std.mem.Allocator, random: std.Random) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    for ([_][]const u8{ "A", "B" }) |name| {
        try source.print(gpa, narrowing_program_head, .{name});

        const count = random.intRangeAtMost(u32, 1, narrowing_statements_max);

        for (0..count) |_| {
            const chosen = random.uintLessThan(u32, narrowing_statements.len);

            try source.print(gpa, "        {s}\n", .{narrowing_statements[chosen]});
        }
    }

    assert(source.items.len > 0);

    return source.toOwnedSlice(gpa);
}

test {
    _ = no_recursion_aliases;
    _ = no_recursion_cross_file;
    _ = no_recursion_javascript;
    _ = no_recursion_python;
    _ = @import("no_recursion_choices_test.zig");
    _ = @import("no_recursion_cycles_test.zig");
    _ = @import("no_recursion_dispatch_test.zig");
    _ = @import("no_recursion_growth_test.zig");
    _ = @import("no_recursion_odin_test.zig");
    _ = @import("no_recursion_python_test.zig");
    _ = @import("no_recursion_rust_test.zig");
    _ = @import("../rust_values_test.zig");
    _ = no_recursion_zig;
}
