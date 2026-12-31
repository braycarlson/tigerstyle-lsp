const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const python_queues = @import("python_queues.zig");
const rust_paths = @import("../rust_paths.zig");
const safety = @import("../safety.zig");
const testing = @import("../testing.zig");
const trivial_assert = @import("../control.zig").trivial_assert;
const Binding = scylla.Front.Bindings.Binding;
const Call = scylla.View.Call;
const Context = @import("../context.zig");
const PythonView = scylla.python.View;
const Range = scylla.Brackets.Range;
const Rule = scylla.Rule;
const RustView = scylla.rust.View;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const View = scylla.View;

const Argument = struct {
    name: []const u8,
    value: []const u8,
};

const Buffered = struct {
    count: u32,
    names: [buffered_names_max][]const u8,
    unnamed: bool,

    fn add(buffered: *Buffered, name: []const u8) void {
        assert(name.len > 0);
        assert(buffered.count <= buffered_names_max);

        if (buffered.holds(name)) return;

        if (buffered.count == buffered_names_max) {
            buffered.unnamed = true;

            return;
        }

        buffered.names[buffered.count] = name;
        buffered.count += 1;
    }

    fn holds(buffered: *const Buffered, name: []const u8) bool {
        assert(name.len > 0);
        assert(buffered.count <= buffered_names_max);

        for (buffered.names[0..buffered.count]) |held| {
            if (std.mem.eql(u8, held, name)) return true;
        }

        return false;
    }
};

const HeapqReported = struct {
    count: u32,
    nodes: [heapq_binding_max]u32,

    const empty: HeapqReported = .{
        .count = 0,
        .nodes = undefined,
    };

    fn report_once(reported: *HeapqReported, sink: *Sink, declaration: PythonView) void {
        const node = declaration.index();
        const span = declaration.span();

        assert(reported.count <= heapq_binding_max);
        assert(span.length > 0);

        for (reported.nodes[0..reported.count]) |seen| {
            if (seen == node) return;
        }

        if (reported.count < heapq_binding_max) {
            reported.nodes[reported.count] = node;
            reported.count += 1;
        }

        sink.report(span, "the queue has no upper bound; give it a fixed capacity");
    }
};

const Holder = struct {
    name: []const u8,
    typed: ?View,
    value: ?View,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Put a limit on everything [...] For example, all loops and all queues " ++
                "must have a fixed upper bound to prevent infinite loops or tail latency " ++
                "spikes.\"",
        },
    },
    .code = "TS056",
    .default_on = false,
    .description = "A queue carries a fixed capacity, so a producer that outruns its consumer " ++
        "fails at the bound rather than growing without limit.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "bounded-queues",
    .severity = .warning,
    .summary = "A queue must have a fixed upper bound",
    .url = "",
};

const alias_depth_max: u32 = 8;
const argument_spread = "*";
const buffered_names_max: u32 = 64;
const builtin_sigil = '@';
const false_word = "False";
const heapq_binding_max: u32 = 64;
const holder_depth_max: u32 = 16;
const name_segment_max: u32 = 4;
const none_word = "None";
const one_value_paths = [_][]const u8{ "oneshot", "watch" };
const path_separator = "::";
const pointer_qualifier = "const";
const python_builtins_modules = [_][]const u8{"builtins"};
const python_collections_modules = [_][]const u8{"collections"};
const python_defaultdict_names = [_][]const u8{"defaultdict"};
const python_factory_keyword = "default_factory";
const python_heapq_modules = [_][]const u8{"heapq"};
const python_heapq_names = [_][]const u8{"heappush"};
const python_import_builtin = "__import__";
const python_list_names = [_][]const u8{"list"};

const python_queue_modules = [_][]const u8{
    "asyncio",
    "collections",
    "multiprocessing",
    "queue",
};

const queue_argument_max: u32 = 8;
const queue_name_max: u32 = 32;
const queue_qualifier_max: u32 = 4;
const rust_bounded_channel_names = [_][]const u8{"channel"};
const rust_channel_modules = [_][]const u8{ "mpmc", "mpsc" };
const rust_function_word = "fn";
const sign_max: u32 = 8;
const target_depth_max: u32 = 16;
const undefined_word = "undefined";
const zig_import_builtin = "@import";
const zig_std_module = "std";

pub fn run(context: *const Context, sink: *Sink) void {
    const names = context.conventions.queue_unbounded_names;
    if (names.len == 0) return;

    assert(names.len > 0);
    assert(names.len <= queue_name_max);

    var buffered: ?Buffered = null;
    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;

        if (rust_macro_of(view)) |macro| {
            rust_macro_scan(context, sink, macro);

            continue;
        }

        const call = view.as_call() orelse continue;
        const span = view.span();
        const callee = call.callee() orelse continue;

        assert(callee.index() > view.index());

        if (calls_a_method(call, callee)) continue;

        const start = head_start(context, span.offset);
        const callee_end = callee.span().end();
        const qualified = context.source[start..callee_end];

        const canonical = queue_canonical(context, qualified, .{
            .callee = callee,
            .end = callee_end,
            .start = start,
        }) orelse {
            if (python_factory_takes_queue(context, view, .{
                .end = callee_end,
                .start = start,
            })) {
                if (!TestScope.holds(context, span.offset)) {
                    sink.report(span, "the queue has no upper bound; give it a fixed capacity");
                }
            }

            continue;
        };

        if (TestScope.holds(context, span.offset)) continue;
        if (bounded_by_an_argument(context, &.{
            .callee_end = callee_end,
            .end = span.end(),
            .qualified = canonical,
        })) continue;
        if (holds_one_value(qualified)) continue;
        if (behind_a_pointer(context, start)) continue;
        if (types_a_parameter(context, view)) continue;
        if (bounded_by_a_buffer(context, call, canonical, &buffered)) continue;

        sink.report(span, "the queue has no upper bound; give it a fixed capacity");
    }

    if (context.front.language == .python) python_heapq_scan(context, sink);
}

fn rust_macro_of(view: View) ?RustView {
    assert(view.index() < view.node_count());

    if (view != .rust) return null;
    if (view.rust.kind() != .macro) return null;

    assert(view.category() == .call);

    return view.rust;
}

fn rust_macro_scan(context: *const Context, sink: *Sink, macro: RustView) void {
    assert(context.front.language == .rust);
    assert(macro.kind() == .macro);

    const span = macro.span();
    const first = context.lexer_index_from(span.offset);
    const last = context.lexer_index_from(span.end());

    assert(first <= last);

    for (context.tokens[first..last], first..) |token, position| {
        if (!token.is_punctuation(.paren_open)) continue;

        const open: u32 = @intCast(position);
        const call = rust_macro_queue(context, .{ .first = first, .open = open }) orelse continue;
        if (TestScope.holds(context, call.offset)) continue;

        sink.report(call, "the queue has no upper bound; give it a fixed capacity");
    }
}

fn rust_macro_queue(context: *const Context, options: struct { first: u32, open: u32 }) ?Span {
    assert(options.first <= options.open);
    assert(options.open < context.tokens.len);

    const start = rust_paths.path_start(context, .{
        .first = options.first,
        .open = options.open,
    }) orelse return null;
    if (rust_path_calls_nothing(context, start)) return null;

    const close = context.pairs.partner_of(options.open) orelse return null;
    const path_last = context.significant_before(options.open) orelse return null;
    const path_end = context.tokens[path_last].end();
    const offset = context.tokens[start].offset;
    const text = context.source[offset..path_end];
    const qualified = generic_queue_of(context, offset, text) orelse return null;
    if (rust_type_declared(context, start)) return null;
    if (rust_reads_another_channel(qualified)) return null;

    const span: Span = .{
        .length = context.tokens[close].end() - offset,
        .offset = offset,
    };

    if (bounded_by_an_argument(context, &.{
        .callee_end = path_end,
        .end = span.end(),
        .qualified = qualified,
    })) return null;

    return span;
}

fn rust_path_calls_nothing(context: *const Context, start: u32) bool {
    assert(context.front.language == .rust);
    assert(start < context.tokens.len);

    const before = context.significant_before(start) orelse return false;
    const token = context.tokens[before];
    if (token.is_punctuation(.dot)) return token.length == 1;
    return std.mem.eql(u8, context.text(token), rust_function_word);
}

fn rust_reads_another_channel(qualified: []const u8) bool {
    assert(qualified.len > 0);

    if (!ends_with_a_name(generics_stripped(qualified), &rust_bounded_channel_names)) return false;

    const module = module_of(qualified) orelse return false;

    assert(module.len < qualified.len);

    return !scan.word_in(&rust_channel_modules, module);
}

fn rust_type_declared(context: *const Context, start: u32) bool {
    assert(context.front.language == .rust);
    assert(start < context.tokens.len);

    const head = context.tokens[start];
    const name = context.text(head);
    const bindings = context.front.bindings();
    var named = context.names().bindings_named(name);

    for (0..bindings.count()) |_| {
        const index = named.next() orelse return false;
        const held = bindings.at(index);
        if (held.class != .type) continue;
        if (!std.mem.eql(u8, context.span_text(held.name), name)) continue;

        const extent = context.view(bindings.scope_at(held.scope).node).span();
        if (extent.offset > head.offset) continue;
        if (head.offset < extent.end()) return true;
    }

    return false;
}

fn queue_canonical(
    context: *const Context,
    qualified: []const u8,
    options: struct { callee: View, end: u32, start: u32 },
) ?[]const u8 {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);
    assert(qualified.len == options.end - options.start);

    return switch (context.front.language) {
        .python => python_queue_of(context, .{ .end = options.end, .start = options.start }) orelse
            python_queues.queue_name_of(context, options.callee.python, &.{
                .modules = &python_queue_modules,
                .names = context.conventions.queue_unbounded_names,
            }),
        .zig => zig_queue_of(context, .{ .end = options.end, .start = options.start }),
        else => generic_queue_of(context, options.start, qualified),
    };
}

fn generic_queue_of(context: *const Context, start: u32, qualified: []const u8) ?[]const u8 {
    assert(start <= context.source.len);
    assert(qualified.len <= context.source.len - start);

    if (qualified.len == 0) return null;
    if (!names_a_queue(context.conventions.queue_unbounded_names, qualified)) return null;
    if (declared_in_the_file(context, start, qualified)) return null;
    return qualified;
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

fn assigned_value_of(context: *const Context, bound: Binding) ?View {
    assert(bound.name.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (bound.node >= context.front.node_count()) return null;

    const declaration = context.view(bound.node).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn unquoted_string(raw: []const u8) ?[]const u8 {
    assert(raw.len > 0);
    assert(raw.len <= std.math.maxInt(u32));

    if (raw.len < 2) return null;

    const first = raw[0];

    switch (first) {
        '"', '\'' => {},
        else => return null,
    }

    if (raw[raw.len - 1] != first) return null;
    return raw[1 .. raw.len - 1];
}

fn python_queue_of(context: *const Context, options: struct { end: u32, start: u32 }) ?[]const u8 {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);

    const names = context.conventions.queue_unbounded_names;

    if (python_resolve_symbol(context, &.{
        .end = options.end,
        .modules = &python_queue_modules,
        .start = options.start,
        .targets = names,
    })) |canonical| return canonical;

    return python_subclass_queue(context, names, .{ .end = options.end, .start = options.start });
}

fn python_resolve_symbol(
    context: *const Context,
    options: *const struct {
        end: u32,
        modules: []const []const u8,
        start: u32,
        targets: []const []const u8,
    },
) ?[]const u8 {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);
    assert(options.modules.len > 0);
    assert(options.targets.len > 0);

    var span_start = options.start;
    var span_end = options.end;

    for (0..alias_depth_max) |_| {
        const raw = scan.trim_ascii(context.source[span_start..span_end]);
        if (raw.len == 0) return null;

        const text = generics_stripped(raw);
        if (text.len == 0) return null;

        const first = context.significant_from(span_start) orelse return null;
        if (context.tokens[first].offset >= span_end) return null;

        if (std.mem.findScalarLast(u8, text, '.')) |dot| {
            const leaf = scan.trim_ascii(text[dot + 1 ..]);
            if (leaf.len == 0) return null;
            if (!scan.word_listed(options.targets, leaf)) return null;
            if (python_prefix_is_module(context, first, options.modules)) return leaf;
            return null;
        }

        const token = context.tokens[first];
        if (token.kind != .identifier) return null;

        const bound = binding_of_token(context, token) orelse {
            if (scan.word_listed(options.targets, text)) return text;
            return null;
        };

        switch (bound.class) {
            .import => return python_imported_name_in(context, bound, &.{
                .modules = options.modules,
                .targets = options.targets,
            }),
            .local, .constant => {
                const value = assigned_value_of(context, bound) orelse return null;
                const next = value.span();

                if (next.offset == span_start) {
                    if (next.end() == span_end) return null;
                }

                span_start = next.offset;
                span_end = next.end();
            },
            else => return null,
        }
    }

    return null;
}

fn python_subclass_queue(
    context: *const Context,
    names: []const []const u8,
    options: struct { end: u32, start: u32 },
) ?[]const u8 {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);

    const raw = scan.trim_ascii(context.source[options.start..options.end]);
    if (raw.len == 0) return null;

    const text = generics_stripped(raw);
    if (text.len == 0) return null;
    if (std.mem.findScalarLast(u8, text, '.') != null) return null;
    if (!scan.word_listed(names, text)) return null;

    const first = context.significant_from(options.start) orelse return null;
    if (context.tokens[first].offset >= options.end) return null;
    if (context.tokens[first].kind != .identifier) return null;

    const bound = binding_of_token(context, context.tokens[first]) orelse return null;
    if (bound.class != .type) return null;
    if (bound.node >= context.front.node_count()) return null;

    const container = context.view(bound.node).declaring_of().as_container() orelse return null;
    if (python_extends_queue(context, container, names)) return text;
    return null;
}

fn python_extends_queue(
    context: *const Context,
    container: View.Container,
    names: []const []const u8,
) bool {
    assert(container.view.span().end() <= context.source.len);
    assert(names.len > 0);

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const extent = base.span();
        if (extent.length == 0) continue;

        if (python_resolve_symbol(context, &.{
            .end = extent.end(),
            .modules = &python_queue_modules,
            .start = extent.offset,
            .targets = names,
        }) != null) return true;
    }

    return false;
}

fn python_prefix_is_module(
    context: *const Context,
    first: u32,
    modules: []const []const u8,
) bool {
    assert(first < context.tokens.len);
    assert(modules.len > 0);

    var current = first;

    for (0..alias_depth_max) |_| {
        const token = context.tokens[current];
        if (token.kind != .identifier) return false;

        const name = context.text(token);

        if (std.mem.eql(u8, name, python_import_builtin)) {
            const module = python_import_call_root(context, current) orelse return false;
            return scan.word_listed(modules, module);
        }

        const bound = binding_of_token(context, token) orelse {
            return scan.word_listed(modules, name);
        };

        switch (bound.class) {
            .import => return python_import_is_module(context, bound, modules),
            .local, .constant => {
                const value = assigned_value_of(context, bound) orelse return false;
                const next = context.significant_from(value.span().offset) orelse return false;
                if (next == current) return false;

                current = next;
            },
            else => return false,
        }
    }

    return false;
}

fn python_import_call_root(context: *const Context, index: u32) ?[]const u8 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    const open = context.significant_after(index) orelse return null;
    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const argument = context.significant_after(open) orelse return null;
    if (context.tokens[argument].kind != .string) return null;

    const inner = unquoted_string(context.text(context.tokens[argument])) orelse return null;
    if (inner.len == 0) return null;

    const dot = std.mem.findScalar(u8, inner, '.') orelse return inner;
    if (dot == 0) return null;
    return inner[0..dot];
}

fn python_import_from_root(context: *const Context, import_view: PythonView) ?[]const u8 {
    assert(import_view.kind() == .import_from);
    assert(import_view.span().end() <= context.source.len);

    const import = import_view.as_import() orelse return null;
    if (import.level() > 0) return null;

    var positions = import_view.positions();
    var started = false;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        switch (import_view.token_kind(position)) {
            .from_keyword => started = true,
            .import_keyword => return null,
            .identifier => if (started) return context.front_text(position),
            else => {},
        }
    }

    return null;
}

fn python_imported_name_in(
    context: *const Context,
    bound: Binding,
    options: *const struct {
        modules: []const []const u8,
        targets: []const []const u8,
    },
) ?[]const u8 {
    assert(options.modules.len > 0);
    assert(options.targets.len > 0);

    if (bound.node >= context.front.node_count()) return null;

    const view = context.view(bound.node);
    if (view != .python) return null;

    const alias = view.python;
    if (alias.kind() != .alias) return null;

    const parent = alias.parent() orelse return null;
    if (parent.kind() != .import_from) return null;

    const module = python_import_from_root(context, parent) orelse return null;
    if (!scan.word_listed(options.modules, module)) return null;

    const original_position = alias.token_first(.identifier) orelse return null;
    const original = context.front_text(original_position);
    if (!scan.word_listed(options.targets, original)) return null;
    return original;
}

fn python_import_is_module(
    context: *const Context,
    bound: Binding,
    modules: []const []const u8,
) bool {
    assert(modules.len > 0);
    assert(bound.class == .import);

    if (bound.node >= context.front.node_count()) return false;

    const view = context.view(bound.node);
    if (view != .python) return false;

    const alias = view.python;
    if (alias.kind() != .alias) return false;

    const parent = alias.parent() orelse return false;

    if (parent.kind() == .import) {
        const root_position = alias.token_first(.identifier) orelse return false;
        return scan.word_listed(modules, context.front_text(root_position));
    }

    if (parent.kind() == .import_from) {
        const module = python_import_from_root(context, parent) orelse return false;
        return scan.word_listed(modules, module);
    }

    return false;
}

fn python_factory_takes_queue(
    context: *const Context,
    view: View,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);

    if (view != .python) return false;

    const py_call = view.python.as_call() orelse return false;
    var keywords = py_call.keywords();

    for (0..keywords.remaining) |_| {
        const keyword = keywords.next() orelse break;
        const name_position = keyword.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(name_position), python_factory_keyword)) continue;

        const value = keyword.value() orelse continue;
        if (python_factory_value_is_queue(context, value)) return true;
    }

    const is_defaultdict = python_resolve_symbol(context, &.{
        .end = options.end,
        .modules = &python_collections_modules,
        .start = options.start,
        .targets = &python_defaultdict_names,
    }) != null;

    if (!is_defaultdict) return false;

    var arguments = py_call.arguments();
    const argument_first = arguments.next() orelse return false;

    return python_factory_value_is_queue(context, argument_first);
}

fn python_factory_value_is_queue(context: *const Context, value: PythonView) bool {
    assert(value.span().end() <= context.source.len);
    assert(context.front.language == .python);

    switch (value.kind()) {
        .attribute, .name_node, .subscript => {},
        else => return false,
    }

    const extent = value.span();
    return python_queue_of(context, .{ .end = extent.end(), .start = extent.offset }) != null;
}

fn zig_queue_of(context: *const Context, options: struct { end: u32, start: u32 }) ?[]const u8 {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);

    var span_start = options.start;
    var span_end = options.end;

    for (0..alias_depth_max) |_| {
        const raw = scan.trim_ascii(context.source[span_start..span_end]);
        if (raw.len == 0) return null;

        const first = context.significant_from(span_start) orelse return null;
        if (context.tokens[first].offset >= span_end) return null;

        if (std.mem.findScalarLast(u8, raw, '.')) |dot| {
            const leaf = scan.trim_ascii(raw[dot + 1 ..]);
            if (leaf.len == 0) return null;
            if (!scan.word_listed(context.conventions.queue_unbounded_names, leaf)) return null;
            if (zig_prefix_is_std(context, first)) return leaf;
            return null;
        }

        const token = context.tokens[first];
        if (token.kind != .identifier) return null;

        const bound = binding_of_token(context, token) orelse return null;
        if (bound.class != .constant) return null;

        const value = assigned_value_of(context, bound) orelse return null;
        const next = value.span();

        if (next.offset == span_start) {
            if (next.end() == span_end) return null;
        }

        span_start = next.offset;
        span_end = next.end();
    }

    return null;
}

fn zig_prefix_is_std(context: *const Context, first: u32) bool {
    assert(first < context.tokens.len);
    assert(context.front.language == .zig);

    var current = first;

    for (0..alias_depth_max) |_| {
        const token = context.tokens[current];
        if (zig_import_is_std(context, current)) return true;
        if (token.kind != .identifier) return false;

        const bound = binding_of_token(context, token) orelse {
            return std.mem.eql(u8, context.text(token), zig_std_module);
        };

        if (bound.class != .constant) return false;

        const value = assigned_value_of(context, bound) orelse return false;
        const next = context.significant_from(value.span().offset) orelse return false;
        if (next == current) return false;

        current = next;
    }

    return false;
}

fn zig_import_is_std(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), zig_import_builtin)) return false;

    const open = context.significant_after(index) orelse return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const argument = context.significant_after(open) orelse return false;
    if (context.tokens[argument].kind != .string) return false;

    const inner = unquoted_string(context.text(context.tokens[argument])) orelse return false;
    return std.mem.eql(u8, inner, zig_std_module);
}

fn head_start(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    const tokens = context.tokens;
    var index = context.lexer_index_from(offset);

    for (0..queue_qualifier_max) |_| {
        if (index < 2) break;
        if (!tokens[index - 1].is_punctuation(.dot)) break;
        if (tokens[index - 2].kind != .identifier) break;

        index -= 2;
    }

    const start = if (index < tokens.len) @min(tokens[index].offset, offset) else offset;

    assert(start <= offset);
    assert(start <= context.source.len);

    return start;
}

fn calls_a_method(call: Call, callee: View) bool {
    assert(callee.index() > call.view.index());

    const receiver = call.receiver() orelse return false;

    assert(std.meta.activeTag(receiver) == std.meta.activeTag(callee));

    return receiver.index() == callee.index();
}

fn declared_in_the_file(context: *const Context, start: u32, qualified: []const u8) bool {
    assert(start <= context.source.len);
    assert(qualified.len <= context.source.len - start);

    const name = generics_stripped(qualified);

    assert(name.len <= qualified.len);

    if (name.len == 0) return names_a_declared_type(context, start);

    const functions = context.tables.functions();

    for (context.tables.rows_named(name)) |row| {
        const function = &functions[row];
        if (!declared_at_file_level(context, function)) continue;
        if (std.mem.eql(u8, function.name.text(context.source), name)) return true;
    }

    return names_a_declared_type(context, start);
}

fn declared_at_file_level(context: *const Context, function: *const scylla.Calls.Function) bool {
    assert(function.node < context.front.node_count());
    assert(function.name.end() <= context.source.len);

    const container = function.container orelse return true;
    const file = context.tables.file_alias orelse return false;

    return container.offset == file.offset;
}

fn names_a_declared_type(context: *const Context, start: u32) bool {
    assert(start <= context.source.len);

    const bindings = context.front.bindings();
    const head = context.significant_from(start) orelse return false;
    const name = context.tokens[head].span();
    const reference = bindings.reference_bound_named(name) orelse return false;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| bindings.at(index),
        else => return false,
    };

    if (bound.node >= context.front.node_count()) return false;

    const container = context.view(bound.node).declaring_of().as_container() orelse return false;

    return !extends_a_queue(context, container);
}

fn extends_a_queue(context: *const Context, container: View.Container) bool {
    assert(container.view.span().end() <= context.source.len);

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const text = base.text(context.source);
        if (text.len == 0) continue;
        if (names_a_queue(context.conventions.queue_unbounded_names, text)) return true;
    }

    return false;
}

fn holds_one_value(qualified: []const u8) bool {
    assert(qualified.len > 0);

    const module = module_of(qualified) orelse return false;

    assert(module.len < qualified.len);

    return scan.word_in(&one_value_paths, module);
}

fn module_of(qualified: []const u8) ?[]const u8 {
    assert(qualified.len > 0);

    const head = generics_stripped(qualified);
    const separator = std.mem.findLast(u8, head, path_separator) orelse return null;
    const path = head[0..separator];
    const parent = std.mem.findLast(u8, path, path_separator);
    const segment = if (parent) |at| at + path_separator.len else 0;

    assert(segment <= path.len);

    return path[segment..];
}

fn behind_a_pointer(context: *const Context, start: u32) bool {
    assert(start <= context.source.len);

    const first = context.lexer_index_from(start);
    var before = context.significant_before(first) orelse return false;

    if (std.mem.eql(u8, context.text(context.tokens[before]), pointer_qualifier)) {
        before = context.significant_before(before) orelse return false;
    }

    assert(before < first);

    if (!context.tokens[before].is_punctuation(.bracket_close)) {
        return context.tokens[before].is_punctuation(.star);
    }

    const open = context.pairs.open_of(before) orelse return false;

    assert(open < before);

    if (open + 1 == before) return true;
    return context.tokens[open + 1].is_punctuation(.star);
}

fn types_a_parameter(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    if (!context.conventions.queue_names_are_types) return false;

    const signature = view.ancestor_of(.parameters) orelse return false;
    const above = signature.parent() orelse return true;
    const function = above.as_function() orelse return true;
    const returned = function.returns() orelse return true;

    assert(signature.index() < view.index());

    return view.span().offset < returned.span().offset;
}

fn names_a_queue(names: []const []const u8, text: []const u8) bool {
    assert(names.len > 0);
    assert(text.len > 0);

    for (names) |name| {
        assert(name.len > 0);

        const prefix = before_the_path(&.{ .path = name, .text = text }) orelse continue;
        if (prefix.len == 0) return true;
        if (std.mem.endsWith(u8, prefix, ".")) return true;
        if (std.mem.endsWith(u8, prefix, ":")) return true;
    }

    return false;
}

fn before_the_path(options: *const struct { path: []const u8, text: []const u8 }) ?[]const u8 {
    assert(options.text.len > 0);
    assert(options.path.len > 0);

    var rest = generics_stripped(options.text);
    var wanted = options.path;

    for (0..name_segment_max) |_| {
        const separator = std.mem.findLast(u8, wanted, path_separator);
        const segment = if (separator) |at| wanted[at + path_separator.len ..] else wanted;
        if (!std.mem.endsWith(u8, rest, segment)) return null;

        rest = rest[0 .. rest.len - segment.len];

        const at = separator orelse return rest;
        if (!std.mem.endsWith(u8, rest, path_separator)) return null;

        rest = generics_stripped(rest[0 .. rest.len - path_separator.len]);
        wanted = wanted[0..at];
    }

    return null;
}

fn generics_stripped(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return text;

    const opener: u8 = switch (text[text.len - 1]) {
        '>' => '<',
        ']' => '[',
        else => return text,
    };

    const closer = text[text.len - 1];
    var depth: u32 = 0;

    for (0..text.len) |skipped| {
        const at = text.len - 1 - skipped;

        if (text[at] == closer) {
            if (!ends_an_arrow(text, at)) depth += 1;
        }

        if (text[at] != opener) continue;

        depth -|= 1;

        if (depth > 0) continue;

        const head = text[0..at];
        if (!std.mem.endsWith(u8, head, path_separator)) return head;
        return head[0 .. head.len - path_separator.len];
    }

    return text;
}

fn ends_an_arrow(text: []const u8, index: usize) bool {
    assert(index < text.len);

    if (text[index] != '>') return false;
    if (index == 0) return false;
    if (text[index - 1] == '-') return true;
    return text[index - 1] == '=';
}

fn bounded_by_an_argument(
    context: *const Context,
    options: *const struct { callee_end: u32, end: u32, qualified: []const u8 },
) bool {
    assert(options.callee_end <= options.end);
    assert(options.qualified.len <= context.source.len);

    const qualified = options.qualified;
    const words = context.conventions.queue_bound_words;
    const zero_words = context.conventions.queue_zero_bound_words;
    const data_first = ends_with_a_name(qualified, context.conventions.queue_data_first_names);
    const opened = context.lexer_index_from(options.callee_end);
    const group = context.pairs.arguments_of(opened) orelse return false;
    if (context.tokens[group.last].end() > options.end) return false;
    if (context.conventions.queue_names_are_types) return names_a_bound(context, group, words);
    if (context.front.language == .odin) return false;

    if (context.front.language == .rust) {
        if (!ends_with_a_name(qualified, &rust_bounded_channel_names)) return false;
    }

    var first = group.first + 1;

    for (0..queue_argument_max) |position| {
        if (first >= group.last) break;

        const last = context.pairs.argument_end(first, group);
        const argument = argument_between(context, .{ .first = first, .last = last }) orelse break;

        first = last + 1;

        if (argument.name.len > 0) {
            if (!scan.word_listed(words, argument.name)) continue;
            return !sets_no_limit(argument.value, scan.word_listed(zero_words, argument.name));
        }

        if (std.mem.startsWith(u8, argument.value, argument_spread)) return true;
        if (position < @intFromBool(data_first)) continue;
        return !sets_no_limit(argument.value, data_first and zero_words.len > 0);
    }

    return false;
}

fn argument_between(
    context: *const Context,
    options: struct { first: u32, last: u32 },
) ?Argument {
    const tokens = context.tokens;

    assert(options.first > 0);
    assert(options.last < tokens.len);

    const start = context.significant_after(options.first - 1) orelse return null;
    const end = context.significant_before(options.last) orelse return null;
    if (start >= options.last) return null;

    assert(start <= end);

    const whole: Argument = .{
        .name = "",
        .value = context.source[tokens[start].offset..tokens[end].end()],
    };

    if (start + 1 >= end) return whole;
    if (tokens[start].kind != .identifier) return whole;

    const operator = context.significant_after(start) orelse return whole;
    if (!tokens[operator].is_punctuation(.assign)) return whole;

    const value = context.significant_after(operator) orelse return whole;
    if (value > end) return whole;

    return .{
        .name = context.text(tokens[start]),
        .value = context.source[tokens[value].offset..tokens[end].end()],
    };
}

fn ends_with_a_name(text: []const u8, names: []const []const u8) bool {
    assert(text.len > 0);
    assert(names.len <= queue_name_max);

    for (names) |name| {
        assert(name.len > 0);

        if (before_the_path(&.{ .path = name, .text = text }) != null) return true;
    }

    return false;
}

fn names_a_bound(context: *const Context, group: Range, words: []const []const u8) bool {
    assert(words.len <= queue_name_max);
    assert(group.first < group.last);
    assert(group.last < context.tokens.len);

    const start = context.tokens[group.first].offset;
    const text = context.source[start..context.tokens[group.last].end()];

    for (words) |word| {
        assert(word.len > 0);

        if (scan.find_word(&.{ .haystack = text, .name = word })) return true;
    }

    return false;
}

fn sets_no_limit(text: []const u8, zero_is_a_limit: bool) bool {
    assert(text.len <= std.math.maxInt(u32));

    var value = scan.stripped_group(text);
    if (value.len == 0) return true;
    if (std.mem.eql(u8, value, none_word)) return true;
    if (zero_is_a_limit) return false;
    if (std.mem.eql(u8, value, false_word)) return true;

    var negative = false;

    for (0..sign_max) |_| {
        if (value[0] != '-') {
            if (value[0] != '+') break;
        }

        if (value[0] == '-') negative = !negative;

        value = scan.stripped_group(value[1..]);

        if (value.len == 0) return false;
    }

    assert(value.len > 0);

    if (!std.ascii.isDigit(value[0])) return false;

    const positive = trivial_assert.number_truth(value) orelse return false;

    return !positive or negative;
}

fn bounded_by_a_buffer(
    context: *const Context,
    call: Call,
    canonical: []const u8,
    memo: *?Buffered,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(canonical.len > 0);

    const constructor = constructor_named(context, canonical) orelse return false;
    if (method_of(context, call.view)) |name| return std.mem.eql(u8, name, constructor);

    if (memo.* == null) memo.* = buffered_in(context);

    const buffered = &memo.*.?;
    const holder = holder_of(context, call.view) orelse return buffered.unnamed;
    if (holder.value) |value| return builds_over_a_buffer(context, value, buffered);
    if (buffered.unnamed) return true;
    return buffered.holds(holder.name);
}

fn constructor_named(context: *const Context, name: []const u8) ?[]const u8 {
    assert(name.len <= context.source.len);

    for (context.conventions.queue_bound_constructors) |path| {
        const separator = std.mem.findScalar(u8, path, '.').?;

        assert(separator > 0);
        assert(separator + 1 < path.len);

        if (std.mem.eql(u8, path[0..separator], name)) return path[separator + 1 ..];
    }

    return null;
}

fn names_a_constructor(context: *const Context, name: []const u8) bool {
    assert(name.len <= context.source.len);

    for (context.conventions.queue_bound_constructors) |path| {
        const separator = std.mem.findScalar(u8, path, '.').?;

        assert(separator + 1 < path.len);

        if (std.mem.eql(u8, path[separator + 1 ..], name)) return true;
    }

    return false;
}

fn method_of(context: *const Context, view: View) ?[]const u8 {
    assert(view.span().end() <= context.source.len);

    const dot = context.significant_from(view.span().end()) orelse return null;
    if (!context.tokens[dot].is_punctuation(.dot)) return null;

    const name = context.significant_after(dot) orelse return null;

    assert(name > dot);

    return context.text(context.tokens[name]);
}

fn buffered_in(context: *const Context) Buffered {
    assert(context.conventions.queue_bound_constructors.len > 0);

    var buffered: Buffered = .{ .count = 0, .names = undefined, .unnamed = false };
    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;
        const call = view.as_call() orelse continue;
        const named = call.name_token() orelse continue;
        if (!names_a_constructor(context, context.front_text(named))) continue;

        add_destination(context, call, &buffered);
    }

    var declarations = context.views(.declaration);

    for (0..declarations.remaining) |_| {
        const view = declarations.next() orelse break;
        const named = view.name_token() orelse continue;
        if (!buffered.holds(context.front_text(named))) continue;

        const typed = type_of(view) orelse continue;
        const name = name_ending_at(context, typed.span().end()) orelse continue;

        buffered.add(name);
    }

    assert(buffered.count <= buffered_names_max);

    return buffered;
}

fn add_destination(context: *const Context, call: Call, buffered: *Buffered) void {
    assert(call.view.span().end() <= context.source.len);
    assert(buffered.count <= buffered_names_max);

    if (owner_of(context, call)) |owner| {
        buffered.add(owner);

        if (!owner_is_a_queue_constructor(context, call, owner)) return;
    }

    const holder = holder_of(context, call.view) orelse {
        buffered.unnamed = true;

        return;
    };

    buffered.add(holder.name);

    const typed = holder.typed orelse return;
    const name = name_ending_at(context, typed.span().end()) orelse return;

    buffered.add(name);
}

fn owner_is_a_queue_constructor(context: *const Context, call: Call, owner: []const u8) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(owner.len > 0);

    if (constructor_named(context, owner) != null) return true;
    if (context.front.language != .zig) return false;

    const receiver = call.receiver() orelse return false;
    const inner = receiver.as_call() orelse return false;
    const callee = inner.callee() orelse return false;
    const start = head_start(context, receiver.span().offset);

    const canonical = zig_queue_of(context, .{
        .end = callee.span().end(),
        .start = start,
    }) orelse return false;

    return constructor_named(context, canonical) != null;
}

fn owner_of(context: *const Context, call: Call) ?[]const u8 {
    assert(call.view.span().end() <= context.source.len);

    const receiver = call.receiver() orelse return null;
    const name = name_ending_at(context, receiver.span().end()) orelse return null;

    assert(name.len > 0);

    if (name[0] == builtin_sigil) return null;
    return name;
}

fn name_ending_at(context: *const Context, offset: u32) ?[]const u8 {
    assert(offset <= context.source.len);

    const tokens = context.tokens;
    var last = context.significant_before(context.lexer_index_from(offset)) orelse return null;

    if (tokens[last].is_punctuation(.paren_close)) {
        const open = context.pairs.partner_of(last) orelse return null;

        last = context.significant_before(open) orelse return null;
    }

    if (tokens[last].kind != .identifier) return null;

    const name = context.text(tokens[last]);

    assert(name.len > 0);

    return name;
}

fn type_of(view: View) ?View {
    assert(view.index() < view.node_count());

    const held = if (view.as_field()) |field|
        field.type_of()
    else if (view.as_declaration()) |declaration|
        declaration.type_of()
    else
        null;

    if (held) |typed| assert(typed.index() > view.index());

    return held;
}

fn value_of(view: View) ?View {
    assert(view.index() < view.node_count());

    const held = if (view.as_field()) |field|
        field.value()
    else if (view.as_declaration()) |declaration|
        declaration.value()
    else
        null;

    if (held) |value| assert(value.index() > view.index());

    return held;
}

fn holder_of(context: *const Context, view: View) ?Holder {
    assert(view.span().end() <= context.source.len);

    var node = view;

    for (0..holder_depth_max) |_| {
        const above = node.parent() orelse return null;

        assert(above.index() < node.index());

        switch (above.category()) {
            .assignment => return assigned_holder(context, node),
            .call, .function, .@"struct" => return null,
            .declaration => return declared_holder(context, &.{ .declared = above, .node = node }),
            .parameters, .@"return" => return function_holder(context, above),
            else => {},
        }

        if (assigned_holder(context, node)) |holder| return holder;

        node = above;
    }

    return null;
}

fn assigned_holder(context: *const Context, node: View) ?Holder {
    assert(node.span().end() <= context.source.len);

    const tokens = context.tokens;
    const first = context.lexer_index_from(node.span().offset);
    const operator = context.significant_before(first) orelse return null;
    if (!tokens[operator].is_punctuation(.assign)) return null;

    var target = context.significant_before(operator) orelse return null;

    assert(target < operator);

    if (tokens[target].is_punctuation(.bracket_close)) {
        const open = context.pairs.partner_of(target) orelse return null;

        target = context.significant_before(open) orelse return null;
    }

    if (tokens[target].kind != .identifier) return null;
    return .{ .name = context.text(tokens[target]), .typed = null, .value = null };
}

fn declared_holder(
    context: *const Context,
    options: *const struct { declared: View, node: View },
) ?Holder {
    assert(options.declared.span().end() <= context.source.len);
    assert(options.declared.index() < options.node.index());

    const named = options.declared.name_token() orelse return null;
    const value = value_of(options.declared);

    var holder: Holder = .{
        .name = context.front_text(named),
        .typed = type_of(options.declared),
        .value = value,
    };

    const built = value orelse return holder;
    const is_undefined = std.mem.eql(u8, built.text(context.source), undefined_word);
    if (is_undefined) holder.value = null;
    if (options.node.index() >= built.index()) holder.value = null;

    assert(holder.name.len > 0);

    return holder;
}

fn function_holder(context: *const Context, view: View) ?Holder {
    assert(view.span().end() <= context.source.len);

    const enclosing = view.enclosing_function() orelse return null;
    const function = enclosing.as_function() orelse return null;
    const named = function.name_token() orelse return null;

    assert(enclosing.index() < view.index());

    return .{ .name = context.front_text(named), .typed = function.returns(), .value = null };
}

fn builds_over_a_buffer(context: *const Context, value: View, buffered: *const Buffered) bool {
    assert(value.span().end() <= context.source.len);
    assert(buffered.count <= buffered_names_max);

    const tokens = context.tokens_in(value.span());

    for (tokens, 1..) |token, next| {
        if (next == tokens.len) break;
        if (token.kind != .identifier) continue;
        if (!tokens[next].is_punctuation(.paren_open)) continue;

        const name = context.text(token);
        if (names_a_constructor(context, name)) return true;
        if (buffered.holds(name)) return true;
    }

    return false;
}

fn python_heapq_scan(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(context.source.len <= std.math.maxInt(u32));

    var reported: HeapqReported = .empty;
    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;
        if (view != .python) continue;

        const call = view.as_call() orelse continue;
        const callee = call.callee() orelse continue;
        if (calls_a_method(call, callee)) continue;

        const span = view.span();
        const start = head_start(context, span.offset);
        const callee_end = callee.span().end();

        const resolved = python_resolve_symbol(context, &.{
            .end = callee_end,
            .modules = &python_heapq_modules,
            .start = start,
            .targets = &python_heapq_names,
        }) orelse continue;

        assert(resolved.len > 0);

        if (TestScope.holds(context, span.offset)) continue;

        const py_call = view.python.as_call() orelse continue;
        var arguments = py_call.arguments();
        const first = (arguments.next() orelse continue).unwrap_parenthesized();

        python_heapq_report_target(context, sink, &reported, .{ .call = view, .target = first });
    }
}

fn python_heapq_report_target(
    context: *const Context,
    sink: *Sink,
    reported: *HeapqReported,
    options: struct { call: View, target: PythonView },
) void {
    assert(context.front.language == .python);
    assert(options.call == .python);

    if (options.target.kind() == .name_node) {
        python_heapq_report_local(context, sink, reported, options.target);

        return;
    }

    if (options.target.kind() != .attribute) return;

    const attribute = python_queues.self_attribute_name(context, options.target) orelse return;
    const class_view = options.call.ancestor_of(.@"struct") orelse return;

    python_heapq_report_attribute(context, sink, reported, &.{
        .attribute = attribute,
        .class_node = class_view.index(),
    });
}

fn python_heapq_report_local(
    context: *const Context,
    sink: *Sink,
    reported: *HeapqReported,
    target: PythonView,
) void {
    assert(target.kind() == .name_node);
    assert(target.span().end() <= context.source.len);

    const first = context.significant_from(target.span().offset) orelse return;
    const token = context.tokens[first];
    if (token.kind != .identifier) return;

    const bound = binding_of_token(context, token) orelse return;

    if (bound.class != .local) {
        if (bound.class != .constant) return;
    }

    if (bound.node >= context.front.node_count()) return;

    const written = context.view(bound.node).python;
    if (written.kind() != .name_node) return;

    const value = safety.no_recursion_python.binding_assigned_value(written) orelse return;
    if (!python_value_is_list(context, .{ .python = value })) return;

    const declaration = python_assignment_around(written) orelse return;
    const span = declaration.span();
    if (span.length == 0) return;
    if (TestScope.holds(context, span.offset)) return;

    reported.report_once(sink, declaration);
}

fn python_assignment_around(target: PythonView) ?PythonView {
    assert(target.kind() == .name_node);
    assert(target.index() < target.node_count());

    var current = target;

    for (0..target_depth_max) |_| {
        current = current.parent() orelse return null;

        switch (current.kind()) {
            .ann_assign, .assign => return current,
            .list, .parenthesized, .tuple => {},
            else => return null,
        }
    }

    return null;
}

fn python_heapq_report_attribute(
    context: *const Context,
    sink: *Sink,
    reported: *HeapqReported,
    options: *const struct { attribute: []const u8, class_node: u32 },
) void {
    assert(options.attribute.len > 0);
    assert(options.class_node < context.front.node_count());

    var declarations = context.views(.declaration);

    for (0..declarations.remaining) |_| {
        const declaration = declarations.next() orelse break;
        if (declaration != .python) continue;

        if (declaration.python.kind() != .assign) {
            if (declaration.python.kind() != .ann_assign) continue;
        }

        const owner = declaration.ancestor_of(.@"struct") orelse continue;
        if (owner.index() != options.class_node) continue;

        const assign = declaration.python.as_assign() orelse continue;
        const attribute = options.attribute;

        const value = python_queues.self_attribute_value(context, assign, attribute) orelse {
            continue;
        };

        if (!python_value_is_list(context, .{ .python = value })) continue;

        const span = declaration.span();
        if (span.length == 0) continue;
        if (TestScope.holds(context, span.offset)) continue;

        reported.report_once(sink, declaration.python);
    }
}

fn python_value_is_list(context: *const Context, value: View) bool {
    assert(context.front.language == .python);
    assert(value == .python);

    const inner = value.python.unwrap_parenthesized();

    switch (inner.kind()) {
        .list, .list_comp => return true,
        .call => {
            const call = inner.as_call() orelse return false;
            const callee = call.callee() orelse return false;
            const extent = callee.span();
            if (extent.length == 0) return false;

            return python_resolve_symbol(context, &.{
                .end = extent.end(),
                .modules = &python_builtins_modules,
                .start = extent.offset,
                .targets = &python_list_names,
            }) != null;
        },
        .bin_op => {
            if (inner.child_at(0)) |left| {
                if (left.unwrap_parenthesized().kind() == .list) return true;
            }

            if (inner.child_at(1)) |right| {
                if (right.unwrap_parenthesized().kind() == .list) return true;
            }

            return false;
        },
        else => return false,
    }
}

test "a deque capped at zero holds nothing" {
    const source = "def run(items):\n    deque(items, maxlen=0)\n" ++
        "    collections.deque(items, maxlen=0)\n    Queue(maxsize=0)\n" ++
        "    deque(items, maxlen=None)\n";

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
}

test "a queue a pointer names is a queue built elsewhere" {
    const referenced = "const Iterator = struct {\n" ++
        "    queue: *std.PriorityQueue(u32, void, less),\n" ++
        "    held: *const std.PriorityQueue(u32, void, less),\n};\n";

    const built = "fn run(gpa: Allocator) void {\n" ++
        "    var queue = std.PriorityQueue(u32, void, less).init(gpa, {});\n    _ = &queue;\n}\n";

    try testing.expect_quiet(@This(), .zig, referenced);
    try testing.expect_anchors(@This(), .zig, built, &.{.{ 2, 17 }});
}

test "a oneshot channel holds one value" {
    const source = "fn run() {\n    let (tx, rx) = oneshot::channel::<u32>();\n" ++
        "    let (sender, receiver) = mpsc::channel::<u32>();\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 3, 30 }});
}

test "a method of a channel field builds no queue" {
    const source = "impl Pool {\n    fn close(&mut self) {\n" ++
        "        self.channel.as_ref().unwrap().send(1).unwrap();\n" ++
        "        drop(self.channel.take().unwrap());\n" ++
        "        let (sender, receiver) = mpsc::channel();\n    }\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 5, 34 }});
}

test "a function the file declares is no queue constructor" {
    const source = "pub fn channel() -> String {\n    String::new()\n}\n\nfn run() {\n" ++
        "    let name = channel();\n    let (sender, receiver) = mpsc::channel();\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 7, 30 }});
}

test "a function a zig file struct declares is no queue constructor" {
    const source = "const Heap = @This();\n\nitems: []u32,\n\n" ++
        "pub fn PriorityQueue(comptime T: type) type {\n    return struct { items: []T };\n}\n\n" ++
        "pub fn build() type {\n    return PriorityQueue(u32);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a watch channel holds one value" {
    const source = "fn run() {\n    let (tx, rx) = crate::sync::watch::channel(0);\n" ++
        "    let (sender, receiver) = std::sync::mpsc::channel();\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 3, 30 }});
}

test "a python queue whose size is not positive grows without limit" {
    const source = "def run():\n    queue.Queue(-1)\n    queue.Queue(maxsize=-1)\n" ++
        "    queue.Queue(maxsize = 0)\n    queue.Queue(0x0)\n    queue.Queue(maxsize=0b0)\n" ++
        "    queue.Queue(0_0)\n    queue.Queue(-0)\n    queue.Queue(0.0)\n    queue.Queue(0e3)\n" ++
        "    queue.Queue(False)\n    queue.Queue((0))\n    queue.Queue(maxsize=(-1))\n" ++
        "    queue.PriorityQueue(- 1)\n    queue.Queue(-0x10)\n    asyncio.Queue(-1)\n" ++
        "    multiprocessing.JoinableQueue(0)\n    multiprocessing.Queue(\n        # none\n" ++
        "        maxsize=  # none\n        -1,\n    )\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 2, 5 },
        .{ 3, 5 },
        .{ 4, 5 },
        .{ 5, 5 },
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 11, 5 },
        .{ 12, 5 },
        .{ 13, 5 },
        .{ 14, 5 },
        .{ 15, 5 },
        .{ 16, 5 },
        .{ 17, 5 },
        .{ 18, 5 },
    });
}

test "a python queue whose size is positive is bounded" {
    const source = "def run(elements, limit):\n    queue.Queue(1)\n    queue.Queue(0x10)\n" ++
        "    queue.Queue(maxsize = 16)\n    queue.Queue(True)\n    queue.Queue(0.5)\n" ++
        "    queue.Queue(--1)\n    queue.Queue(elements)\n    queue.Queue(maxsize=limit)\n" ++
        "    asyncio.Queue(1_000)\n    multiprocessing.Queue(maxsize=(4))\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python deque is bounded by its second argument" {
    const open = "def run(items):\n    collections.deque(items, maxlen = None)\n" ++
        "    deque(items, None)\n    deque(items, maxlen=(None))\n    deque(iterable=items)\n" ++
        "    deque(deque(items, maxlen=3))\n";

    const bounded = "def run(items, limit):\n    deque(items, 0)\n    deque(items, 0x0)\n" ++
        "    deque(items, False)\n    deque(items, maxlen = 0)\n    deque(items, maxlen=limit)\n" ++
        "    deque(items, limit)\n    deque(maxlen=3, iterable=items)\n";

    try testing.expect_quiet(@This(), .python, bounded);

    try testing.expect_anchors(@This(), .python, open, &.{
        .{ 2, 5 },
        .{ 3, 5 },
        .{ 4, 5 },
        .{ 5, 5 },
        .{ 6, 5 },
    });
}

test "an argument that names no size sets no bound" {
    const python = "def run(context):\n    multiprocessing.queues.Queue(ctx=context)\n" ++
        "    multiprocessing.queues.Queue(4, ctx=context)\n" ++
        "    multiprocessing.queues.Queue(ctx=context, maxsize=4)\n";

    const odin = "package fixture\n\nimport \"core:container/queue\"\n\nrun :: proc() {\n" ++
        "    held: queue.Queue(int)\n    queue.init(&held, allocator = context.temp_allocator)\n" ++
        "    queue.init(&held, 0, context.temp_allocator)\n    queue.init(q = &held)\n" ++
        "    queue.init(&held, capacity = 16)\n    queue.init(q = &held, capacity = 16)\n" ++
        "    queue.init(&held, 16, context.temp_allocator)\n" ++
        "    buf: [16]int\n    queue.init_from_slice(&held, buf[:])\n" ++
        "    queue.init_with_contents(&held, buf[:])\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{.{ 2, 5 }});

    try testing.expect_anchors(@This(), .odin, odin, &.{
        .{ 7, 11 },
        .{ 8, 11 },
        .{ 9, 11 },
        .{ 10, 11 },
        .{ 11, 11 },
        .{ 12, 11 },
    });
}

test "an unpacked argument may hold the size" {
    const source = "def run(items, options, sizes):\n    queue.Queue(*sizes)\n" ++
        "    queue.Queue(**options)\n    deque(*sizes)\n    deque(items, *sizes)\n" ++
        "    deque(items, **options)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a queue named through an import expression is the same queue" {
    const zig = "pub const Events = @import(\"std\").PriorityQueue(u32, void, less);\n" ++
        "pub const Jobs = @import(\"std\").Deque(u32);\n" ++
        "pub const Held = *const @import(\"std\").PriorityDequeue(u32, void, less);\n";

    const python = "from multiprocessing import get_context\nimport multiprocessing as mp\n\n" ++
        "def run():\n    multiprocessing.get_context(\"spawn\").Queue()\n" ++
        "    multiprocessing.get_context(\"spawn\").Queue(4)\n" ++
        "    __import__(\"queue\").Queue()\n" ++
        "    ctx = get_context(\"spawn\")\n    ctx.Queue()\n" ++
        "    mp_context = mp.get_context()\n    mp_context.SimpleQueue()\n" ++
        "    mp.Manager().Queue()\n    mp.Manager().Queue(8)\n";

    try testing.expect_anchors(@This(), .zig, zig, &.{ .{ 1, 20 }, .{ 2, 18 } });

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 5, 5 },
        .{ 7, 5 },
        .{ 9, 5 },
        .{ 11, 5 },
        .{ 12, 5 },
    });
}

test "a generic argument leaves the name of a queue" {
    const rust = "fn run() {\n    let a = mpsc::channel::<(u32, String)>();\n" ++
        "    let b = VecDeque::<u32>::new();\n" ++
        "    let c = VecDeque::<(u32, u32)>::with_capacity(0);\n" ++
        "    let d = mpsc::channel::<fn(u32) -> u32>();\n" ++
        "    let e = mpsc::channel::<Vec::<u32>>();\n" ++
        "    let f = VecDeque::<u32>::with_capacity(16);\n" ++
        "    let g = oneshot::channel::<(u32, u32)>();\n" ++
        "    let h = Vec::<VecDeque<u32>>::new();\n}\n";

    const python = "def run():\n    collections.deque[int]()\n    queue.Queue[int](0)\n" ++
        "    queue.Queue[int](4)\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{
        .{ 2, 13 },
        .{ 3, 13 },
        .{ 4, 13 },
        .{ 5, 13 },
        .{ 6, 13 },
        .{ 7, 13 },
    });

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 2, 5 }, .{ 3, 5 } });
}

test "a zig deque that takes an allocator grows without limit" {
    const source = "const Jobs = std.Deque(Job);\n\nconst Server = struct {\n" ++
        "    held: std.Deque(Job) = .empty,\n    late: std.Deque(Job),\n" ++
        "    queues: [2]std.Deque(Job),\n};\n\nfn run(gpa: Allocator) !void {\n" ++
        "    var empty: std.Deque(u32) = .empty;\n" ++
        "    var sized = try std.Deque(u32).initCapacity(gpa, 16);\n" ++
        "    var typed: std.Deque(u32) = try .initCapacity(gpa, 16);\n" ++
        "    _ = .{ &empty, &sized, &typed };\n}\n\n" ++
        "fn made(gpa: Allocator) !std.Deque(u32) {\n    return .initCapacity(gpa, 16);\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 1, 14 },
        .{ 4, 11 },
        .{ 5, 11 },
        .{ 6, 16 },
        .{ 10, 16 },
        .{ 11, 21 },
        .{ 12, 16 },
        .{ 16, 26 },
    });
}

test "a zig deque over a buffer holds what the buffer holds" {
    const source = "fn run(buffer: []u32, other: []u32) void {\n" ++
        "    var first = std.Deque(u32).initBuffer(buffer);\n" ++
        "    var second: std.Deque(u32) = .initBuffer(buffer);\n" ++
        "    var third: std.Deque(u32) = std.Deque(u32).initBuffer(buffer);\n" ++
        "    var fourth: std.Deque(u32) = undefined;\n    fourth = .initBuffer(buffer);\n" ++
        "    var fifth: std.Deque(u32) = made(other);\n" ++
        "    _ = .{ &first, &second, &third, &fourth, &fifth };\n}\n\n" ++
        "fn made(buffer: []u32) std.Deque(u32) {\n    return .initBuffer(buffer);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig field whose container gives it a buffer is bounded" {
    const named = "const Server = struct {\n    held: std.Deque(Job),\n" ++
        "    late: ?std.Deque(Job) = undefined,\n    queues: [2]std.Deque(Job),\n" ++
        "    spare: [2]std.Deque(Job),\n\n    fn init(server: *Server, buffer: []Job) void {\n" ++
        "        server.* = .{\n            .held = .initBuffer(buffer),\n" ++
        "            .queues = .{ .initBuffer(buffer), .initBuffer(buffer) },\n" ++
        "            .spare = undefined,\n        };\n" ++
        "        server.late = std.Deque(Job).initBuffer(buffer);\n" ++
        "        server.spare[0] = .initBuffer(buffer);\n    }\n};\n";

    const pointed = "const Server = struct {\n    queues: [2]std.Deque(Job),\n\n" ++
        "    fn init(server: *Server, buffer: []Job) void {\n" ++
        "        for (&server.queues) |*queue| queue.* = .initBuffer(buffer);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, named);
    try testing.expect_quiet(@This(), .zig, pointed);
}

test "a buffer reaches a zig deque through any expression" {
    const source = "const Server = struct {\n    chosen: std.Deque(Job),\n" ++
        "    given: std.Deque(Job),\n    labelled: std.Deque(Job),\n" ++
        "    reused: std.Deque(Job),\n    switched: std.Deque(Job),\n\n" ++
        "    fn init(server: *Server, held: ?std.Deque(Job), full: bool, buffer: []Job) void {\n" ++
        "        server.* = .{\n" ++
        "            .chosen = if (full) held.? else .initBuffer(buffer),\n" ++
        "            .given = held orelse .initBuffer(buffer),\n" ++
        "            .labelled = named: {\n                const part = buffer[0..1];\n" ++
        "                break :named .initBuffer(part);\n            },\n" ++
        "            .reused = undefined,\n            .switched = switch (full) {\n" ++
        "                false => .initBuffer(buffer),\n                true => held.?,\n" ++
        "            },\n        };\n" ++
        "        server.reused = @TypeOf(server.reused).initBuffer(buffer);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a name for a zig deque is bounded where its values take a buffer" {
    const typed = "const Jobs = std.Deque(Job);\n\nfn run(buffer: []Job) void {\n" ++
        "    var jobs: Jobs = .initBuffer(buffer);\n    _ = &jobs;\n}\n";

    const called = "const Jobs = std.Deque(Job);\n\nfn run(buffer: []Job) void {\n" ++
        "    var jobs = Jobs.initBuffer(buffer);\n    _ = &jobs;\n}\n";

    const held = "const Server = struct {\n    const Jobs = std.Deque(Job);\n\n    held: Jobs,\n" ++
        "\n    fn init(buffer: []Job) Server {\n" ++
        "        return .{ .held = .initBuffer(buffer) };\n    }\n};\n";

    const generic = "fn Queue(comptime T: type) type {\n    return std.Deque(T);\n}\n\n" ++
        "fn run(buffer: []Job) void {\n    var jobs: Queue(Job) = .initBuffer(buffer);\n" ++
        "    _ = &jobs;\n}\n";

    try testing.expect_quiet(@This(), .zig, typed);
    try testing.expect_quiet(@This(), .zig, called);
    try testing.expect_quiet(@This(), .zig, held);
    try testing.expect_quiet(@This(), .zig, generic);
}

test "a buffer for one zig value bounds no other queue" {
    const source = "const Server = struct {\n    events: std.PriorityQueue(u32, void, less),\n" ++
        "    held: std.Deque(u32),\n    list: std.ArrayList(u32),\n\n" ++
        "    fn init(buffer: []u32) Server {\n        return .{\n            .events = .empty,\n" ++
        "            .held = .empty,\n            .list = .initBuffer(buffer),\n        };\n" ++
        "    }\n};\n\nfn run(buffer: []u32) void {\n" ++
        "    var held = std.ArrayList(u32).initBuffer(buffer);\n" ++
        "    var jobs: std.Deque(u32) = .empty;\n    _ = .{ &held, &jobs };\n}\n\n" ++
        "fn other(buffer: []u32) void {\n    var jobs: std.Deque(u32) = .initBuffer(buffer);\n" ++
        "    _ = &jobs;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 2, 13 }, .{ 3, 11 }, .{ 17, 15 } });
}

test "a zig parameter names a queue its caller built" {
    const source = "fn sum(jobs: std.Deque(u32), events: PriorityQueue(u32, void, less)) u32 {\n" ++
        "    return @intCast(jobs.len + events.count());\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a queue a slice names is a queue built elsewhere" {
    const source = "const Server = struct {\n    first: []std.Deque(Job),\n" ++
        "    second: []const std.Deque(Job),\n" ++
        "    third: [*]std.PriorityQueue(u32, void, less),\n" ++
        "    fourth: [2]std.PriorityQueue(u32, void, less),\n};\n\n" ++
        "fn run(gpa: Allocator) !void {\n    const held = try gpa.alloc(std.Deque(Job), 4);\n" ++
        "    _ = held;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 5, 16 }, .{ 9, 32 } });
}

test "a type the file declares under the name of a queue is no library queue" {
    const rust = "pub struct LinkedList<T> {\n    head: Option<T>,\n}\n\n" ++
        "pub enum VecDeque {\n    Empty,\n}\n\npub fn build() {\n" ++
        "    let a = LinkedList::new();\n    let b = LinkedList::<u32>::new();\n" ++
        "    let c = VecDeque::new();\n    let d = std::collections::LinkedList::<u32>::new();\n" ++
        "    let e = std::collections::VecDeque::new();\n}\n";

    const imported = "use std::collections::VecDeque;\n\npub struct Held {\n" ++
        "    items: VecDeque<u32>,\n}\n\npub fn build() -> Held {\n" ++
        "    Held { items: VecDeque::new() }\n}\n";

    const python = "import queue\n\n\nclass Queue:\n    pass\n\n\n" ++
        "class LifoQueue(queue.LifoQueue):\n    pass\n\n\ndef build():\n    Queue()\n" ++
        "    queue.Queue()\n    LifoQueue()\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{ .{ 13, 13 }, .{ 14, 13 } });
    try testing.expect_anchors(@This(), .rust, imported, &.{.{ 8, 19 }});
    try testing.expect_anchors(@This(), .python, python, &.{ .{ 14, 5 }, .{ 15, 5 } });
}

test "a queue imported from outside the standard library is no library queue" {
    const models = "from support.models import Queue\n\ndef run():\n" ++
        "    Queue(name=\"support\")\n";

    const kombu = "from kombu import Queue\n\ndef run():\n    Queue(name=\"default\")\n";
    const redis_queue = "from rq import Queue\n\ndef run(redis):\n    Queue(connection=redis)\n";
    const sqs = "def run(sqs):\n    sqs.Queue(url=\"a\")\n";

    const zig = "const bounded = @import(\"bounded.zig\");\n\nfn run() void {\n" ++
        "    var jobs: bounded.Deque(u32, 4) = .empty;\n    _ = &jobs;\n}\n";

    try testing.expect_quiet(@This(), .python, models);
    try testing.expect_quiet(@This(), .python, kombu);
    try testing.expect_quiet(@This(), .python, redis_queue);
    try testing.expect_quiet(@This(), .python, sqs);
    try testing.expect_quiet(@This(), .zig, zig);
}

test "an aliased standard library queue reports as that queue" {
    const python = "from collections import deque as ring\nimport queue\n\n" ++
        "Jobs = queue.Queue\n\ndef run(items):\n    ring()\n    ring(items)\n" ++
        "    ring(items, 16)\n    ring(items, maxlen=0)\n    Jobs()\n    Jobs(8)\n";

    const zig = "const std = @import(\"std\");\nconst Heap = std.PriorityQueue;\n" ++
        "const Ring = std.Deque;\n\nfn run(buffer: []u32) void {\n" ++
        "    var jobs: Heap(u32, void, less) = .empty;\n" ++
        "    var open: Ring(u32) = .empty;\n" ++
        "    var bounded: Ring(u32) = .initBuffer(buffer);\n" ++
        "    var late: Ring(u32) = undefined;\n" ++
        "    late = Ring(u32).initBuffer(buffer);\n" ++
        "    _ = .{ &jobs, &open, &bounded, &late };\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 11, 5 },
    });

    try testing.expect_anchors(@This(), .zig, zig, &.{ .{ 6, 15 }, .{ 7, 15 } });
}

test "a python factory given an unbounded queue reports" {
    const open = "from collections import defaultdict, deque\n" ++
        "from dataclasses import dataclass, field\n\n" ++
        "def run():\n    groups = defaultdict(deque)\n    return groups\n\n" ++
        "@dataclass\nclass Held:\n    items: deque = field(default_factory=deque)\n";

    const bounded = "from collections import defaultdict, deque\n" ++
        "from dataclasses import dataclass, field\n" ++
        "from support.models import Queue\n\n" ++
        "def run():\n    groups = defaultdict(lambda: deque(maxlen=9))\n" ++
        "    models = defaultdict(Queue)\n    return groups, models\n\n" ++
        "@dataclass\nclass Held:\n" ++
        "    items: deque = field(default_factory=lambda: deque(maxlen=9))\n" ++
        "    tickets: Queue = field(default_factory=Queue)\n";

    try testing.expect_anchors(@This(), .python, open, &.{ .{ 5, 14 }, .{ 10, 20 } });
    try testing.expect_quiet(@This(), .python, bounded);
}

test "every rust deque heap and linked list constructor reports while bounded channels stay quiet" {
    const source = "fn run(items: Vec<u32>) {\n" ++
        "    let a: VecDeque<u32> = VecDeque::with_capacity(16);\n" ++
        "    let b: VecDeque<u32> = VecDeque::default();\n" ++
        "    let c = VecDeque::from(items.clone());\n" ++
        "    let d: VecDeque<u32> = VecDeque::from_iter([1, 2]);\n" ++
        "    let e: BinaryHeap<u32> = BinaryHeap::with_capacity(16);\n" ++
        "    let f: BinaryHeap<u32> = BinaryHeap::default();\n" ++
        "    let g = BinaryHeap::from(items);\n" ++
        "    let h: BinaryHeap<u32> = BinaryHeap::from_iter([1, 2]);\n" ++
        "    let i: LinkedList<u32> = LinkedList::default();\n" ++
        "    let j = LinkedList::from([1, 2]);\n" ++
        "    let k: LinkedList<u32> = LinkedList::from_iter([1, 2]);\n" ++
        "    let (tx, rx) = tokio::sync::mpsc::channel(32);\n" ++
        "    let _ = (a, b, c, d, e, f, g, h, i, j, k, tx, rx);\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{
        .{ 2, 28 },
        .{ 3, 28 },
        .{ 4, 13 },
        .{ 5, 28 },
        .{ 6, 30 },
        .{ 7, 30 },
        .{ 8, 13 },
        .{ 9, 30 },
        .{ 10, 30 },
        .{ 11, 13 },
        .{ 12, 30 },
    });
}

test "TIGER-1889 a rust type that shares the hash slot of a queue does not declare the queue" {
    const reported = "struct Iagy;\n\nfn run() -> usize {\n" ++
        "    let held = vec![VecDeque::<u32>::new()];\n    held.len()\n}\n";

    const quiet = "struct VecDeque;\n\nfn run() -> usize {\n" ++
        "    let held = vec![VecDeque::<u32>::new()];\n    held.len()\n}\n";

    try testing.expect_anchors(@This(), .rust, reported, &.{.{ 4, 21 }});
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "TIGER-1496 a rust constructor inside a macro call reports as it does outside one" {
    const reported = "use std::collections::{LinkedList, VecDeque};\n\n" ++
        "macro_rules! build {\n    ($($e:tt)*) => { $($e)* };\n}\n\n" ++
        "fn a() -> VecDeque<u32> { build!(VecDeque::with_capacity(4)) }\n" ++
        "fn b() -> Vec<VecDeque<u32>> { vec![VecDeque::new()] }\n" ++
        "fn c() -> LinkedList<u32> { build!(LinkedList::new()) }\n" ++
        "fn d() -> VecDeque<Vec<u32>> { build!(VecDeque::<Vec<u32>>::new()) }\n" ++
        "fn e() -> VecDeque<u32> { build!(std::collections::VecDeque::new()) }\n" ++
        "fn f() -> Pair { build!(mpsc::channel::<u32>()) }\n" ++
        "build! { fn g() -> VecDeque<u32> { VecDeque::new() } }\n\n" ++
        "mod inner {\n    pub struct VecDeque;\n}\n";

    const quiet = "pub mod oneshot { pub fn channel() -> u32 { 1 } }\n\n" ++
        "fn a() -> u32 { build!(oneshot::channel()) }\n" ++
        "fn g() -> bool { matches!(&*features::channel(), \"nightly\" | \"dev\") }\n" ++
        "fn h() -> bool { matches!(crate::core::features::channel::<u32>(), 1) }\n" ++
        "fn b() -> Pair { build!(mpsc::channel(32)) }\n" ++
        "fn c(held: &Held) -> u32 { build!(held.channel()) }\n" ++
        "build! { fn channel() -> u32 { 1 } }\n" ++
        "fn d() -> VecDeque<u32> { build!(VecDeque::clear) }\n\n" ++
        "fn e() {\n    struct VecDeque;\n    build!(VecDeque::new())\n}\n\n" ++
        "#[test]\nfn f() {\n    let _ = vec![LinkedList::new()];\n}\n";

    const declared = "fn channel() -> u32 { 1 }\n\nfn a() -> u32 { build!(channel()) }\n";

    try testing.expect_anchors(@This(), .rust, reported, &.{
        .{ 7, 34 },
        .{ 8, 37 },
        .{ 9, 36 },
        .{ 10, 39 },
        .{ 11, 34 },
        .{ 12, 25 },
        .{ 13, 36 },
    });
    try testing.expect_quiet(@This(), .rust, quiet);
    try testing.expect_quiet(@This(), .rust, declared);
}

test "TIGER-823 a python queue of a manager or context reports through its receiver" {
    const source = "import multiprocessing as mp\nfrom multiprocessing import Manager\n\n\n" ++
        "def documented():\n    with Manager() as manager:\n        return manager.Queue()\n\n\n" ++
        "def nested():\n    ctx = mp.get_context(\"spawn\")\n" ++
        "    with ctx.Manager() as manager:\n" ++
        "        return manager.JoinableQueue()\n\n\nclass Pool:\n    def __init__(self):\n" ++
        "        self.manager = mp.Manager()\n        self.jobs = self.manager.Queue()\n" ++
        "        self.held = self.manager.Queue(8)\n";

    const unrelated = "from boto import Manager\n\n\ndef run(client):\n" ++
        "    with Manager() as manager:\n        manager.Queue()\n\n    client.Queue()\n\n\n" ++
        "class Pool:\n    def __init__(self, manager):\n        self.manager = manager\n" ++
        "        self.jobs = self.manager.Queue()\n";

    try testing.expect_anchors(
        @This(),
        .python,
        source,
        &.{ .{ 7, 16 }, .{ 13, 16 }, .{ 19, 21 } },
    );

    try testing.expect_quiet(@This(), .python, unrelated);
}

test "TIGER-1538 a python heap bound by unpacking reports at its binding" {
    const source = "import heapq\n\n\ndef run(start):\n    costs, heap = {}, [start]\n" ++
        "    heapq.heappush(heap, 1)\n\n\nclass Held:\n    def __init__(self):\n" ++
        "        self.items, self.heap = {}, []\n\n    def add(self, item):\n" ++
        "        heapq.heappush(self.heap, item)\n";

    const quiet = "import heapq\n\n\ndef run(rows):\n    heap, costs = rows\n" ++
        "    heapq.heappush(heap, 1)\n    costs, held = [], rows\n" ++
        "    heapq.heappush(held, 1)\n    return costs\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 5, 5 }, .{ 11, 9 } });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "TIGER-1782 a python list that only heapify and heappop touch does not grow" {
    const source = "import heapq\n\nheld = []\n\n\ndef smallest(values):\n" ++
        "    items = list(values)\n    heapq.heapify(items)\n    return heapq.heappop(items)\n" ++
        "\n\ndef add(value):\n    heapq.heappush(held, value)\n\n\ndef outer():\n" ++
        "    pending = []\n\n    def inner(value):\n        heapq.heappush(pending, value)\n\n" ++
        "    return inner\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 3, 1 }, .{ 17, 5 } });
}

test "TIGER-1785 a python queue imported through a version fallback reports" {
    const handled = "try:\n    from queue import Queue\nexcept ImportError:\n" ++
        "    from Queue import Queue\n\nheld = Queue()\n";

    const branched = "import sys\n\nif sys.version_info >= (3,):\n    import queue\nelse:\n" ++
        "    import Queue as queue\n\nheld = queue.Queue()\nsized = queue.Queue(4)\n";

    const foreign = "try:\n    from queue import Queue\nexcept ImportError:\n" ++
        "    from held import Queue\n\nheld = Queue()\n";

    const legacy = "from Queue import Queue\n\nheld = Queue()\n";

    try testing.expect_anchors(@This(), .python, handled, &.{.{ 6, 8 }});
    try testing.expect_anchors(@This(), .python, branched, &.{.{ 8, 8 }});
    try testing.expect_quiet(@This(), .python, foreign);
    try testing.expect_quiet(@This(), .python, legacy);
}

test "a python list driven by heapq reports once at its binding" {
    const local_and_attribute = "import heapq\nfrom heapq import heappush\n\n\n" ++
        "def run(grouped):\n" ++
        "    heap = []\n" ++
        "    heapq.heappush(heap, 1)\n" ++
        "    heapq.heappush(heap, 2)\n" ++
        "    candidates = list(range(len(grouped)))\n" ++
        "    heappush(candidates, 3)\n" ++
        "    items = [3, 1, 2]\n" ++
        "    heapq.heapify(items)\n" ++
        "    plain = [1, 2, 3]\n" ++
        "    return heap, candidates, items, plain\n\n\n" ++
        "class Manager:\n" ++
        "    def __init__(self):\n" ++
        "        self.scc_queue: list[int] = []\n" ++
        "        self.other: list[int] = []\n\n" ++
        "    def submit(self, item):\n" ++
        "        heappush(self.scc_queue, item)\n";

    const non_heapq = "from custom import heappush\n\n\n" ++
        "def run(items):\n" ++
        "    heap = []\n" ++
        "    heappush(heap, 1)\n" ++
        "    heapq.heappush(items, 1)\n" ++
        "    return heap\n";

    try testing.expect_anchors(@This(), .python, local_and_attribute, &.{
        .{ 6, 5 },
        .{ 9, 5 },
        .{ 19, 9 },
    });

    try testing.expect_quiet(@This(), .python, non_heapq);
}
