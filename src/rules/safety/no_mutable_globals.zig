const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_global_statement = @import("no_global_statement.zig");
const no_recursion_python = @import("no_recursion_python.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Category = scylla.View.Category;
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const JsCall = scylla.javascript.Call;
const JsSemantic = @typeInfo(@FieldType(scylla.Front.Bindings, "javascript")).pointer.child;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const NameLists = @import("../name_lists.zig");
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const RustResolver = @import("../rust_resolver.zig");
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const AttributeSite = struct {
    attribute: u32,
    receiver: u32,
};

const Clause = struct {
    end: u32,
    start: u32,
};

const JsExprWork = struct {
    cast_mutable: bool,
    view: JsView,
};

const JsHostMember = struct {
    host: Span,
    name: ?[]const u8,
};

const JsMember = struct {
    name: []const u8,
    object: JsView,
};

const JsNames = struct {
    count: u32 = 0,
    spans: [js_pattern_names_max]Span = undefined,

    fn push(names: *JsNames, span: Span) void {
        assert(names.count <= js_pattern_names_max);
        assert(span.length > 0);

        if (names.count >= js_pattern_names_max) return;

        names.spans[names.count] = span;
        names.count += 1;
    }

    fn slice(names: *const JsNames) []const Span {
        assert(names.count <= js_pattern_names_max);

        return names.spans[0..names.count];
    }
};

const JsReported = struct {
    globals: ReportedNames = .{},
    hosts: ReportedNames = .{},
};

const GroupNames = struct {
    close: u32,
    context: *const Context,
    inner: u32,
    offset: u32,
    open: u32,
    state: State = .specification_start,

    const State = enum {
        after_comma,
        after_ident,
        skip_specification,
        specification_start,
    };

    fn next(names: *GroupNames) ?u32 {
        const tokens = names.context.tokens;

        assert(names.open < names.offset);
        assert(names.offset <= names.close + 1);

        if (names.offset >= names.close) return null;

        for (tokens[names.offset..names.close], names.offset..) |token, position| {
            const offset: u32 = @intCast(position);

            if (token.kind == .comment) continue;
            if (names.context.pairs.depth_of(offset) != names.inner) continue;

            if (token.is_punctuation(.semicolon)) {
                names.state = .specification_start;

                continue;
            }

            if (token.kind == .newline) {
                if (names.state == .after_comma) continue;

                if (!go_line_continues(names.context, .{
                    .floor = names.open,
                    .newline = offset,
                })) {
                    names.state = .specification_start;
                }

                continue;
            }

            switch (names.state) {
                .specification_start, .after_comma => {
                    if (token.kind == .identifier) {
                        names.state = .after_ident;
                        names.offset = offset + 1;

                        return offset;
                    }

                    names.state = .skip_specification;
                },
                .after_ident => {
                    names.state = if (token.is_punctuation(
                        .comma,
                    )) .after_comma else .skip_specification;
                },
                .skip_specification => {},
            }
        }

        names.offset = names.close;

        return null;
    }
};

const PythonGlobalDecl = struct {
    name: Span,
    scope: u32,
};

const PythonGlobalDecls = struct {
    count: u32 = 0,
    items: [python_global_declarations_max]PythonGlobalDecl = undefined,

    fn contains(
        declarations: *const PythonGlobalDecls,
        scope: u32,
        options: *const struct { name: []const u8, source: []const u8 },
    ) bool {
        assert(declarations.count <= python_global_declarations_max);
        assert(options.name.len > 0);
        assert(options.name.len <= options.source.len);

        for (declarations.items[0..declarations.count]) |declaration| {
            if (declaration.scope != scope) continue;
            if (std.mem.eql(u8, declaration.name.text(options.source), options.name)) return true;
        }

        return false;
    }

    fn push(declarations: *PythonGlobalDecls, declaration: PythonGlobalDecl) void {
        assert(declarations.count <= python_global_declarations_max);
        assert(declaration.name.length > 0);

        if (declarations.count >= python_global_declarations_max) return;

        declarations.items[declarations.count] = declaration;
        declarations.count += 1;
    }
};

const PythonClass = struct {
    name: []const u8,
    view: View,
};

const PythonImport = struct {
    level: u32,
    segments: []const Span,
};

const PythonModulePosition = enum {
    conditional,
    import_fallback,
    not_module,
    unconditional,
};

const PythonNameSlot = struct {
    flags: u16,
    import_last: u32,
    length: u16,
    offset: u32,

    const empty_offset: u32 = std.math.maxInt(u32);
    const import_none: u32 = std.math.maxInt(u32);
    const flag_global_rebound: u16 = 0x0008;
    const flag_mutated: u16 = 0x0004;
    const flag_reported: u16 = 0x0010;
    const mask_bindings: u16 = 0x0003;

    fn binding_count(slot: *const PythonNameSlot) u16 {
        assert(slot.offset != empty_offset);

        const count = slot.flags & mask_bindings;

        assert(count <= 2);

        return count;
    }

    fn increment_binding(slot: *PythonNameSlot) void {
        assert(slot.offset != empty_offset);

        const count = slot.flags & mask_bindings;

        if (count < 2) slot.flags = (slot.flags & ~mask_bindings) | (count + 1);
    }

    fn is_global_rebound(slot: *const PythonNameSlot) bool {
        assert(slot.offset != empty_offset);

        return (slot.flags & flag_global_rebound) != 0;
    }

    fn is_mutated(slot: *const PythonNameSlot) bool {
        assert(slot.offset != empty_offset);

        return (slot.flags & flag_mutated) != 0;
    }

    fn is_reported(slot: *const PythonNameSlot) bool {
        assert(slot.offset != empty_offset);

        return (slot.flags & flag_reported) != 0;
    }

    fn mark_global_rebound(slot: *PythonNameSlot) void {
        assert(slot.offset != empty_offset);

        slot.flags |= flag_global_rebound;
    }

    fn mark_mutated(slot: *PythonNameSlot) void {
        assert(slot.offset != empty_offset);

        slot.flags |= flag_mutated;
    }

    fn mark_reported(slot: *PythonNameSlot) void {
        assert(slot.offset != empty_offset);

        slot.flags |= flag_reported;
    }
};

const PythonNameTable = struct {
    overflowed: bool,
    slots: [python_table_slots]PythonNameSlot,

    fn clear(table: *PythonNameTable) void {
        table.overflowed = false;

        for (&table.slots) |*slot| {
            slot.* = .{
                .flags = 0,
                .import_last = PythonNameSlot.import_none,
                .length = 0,
                .offset = PythonNameSlot.empty_offset,
            };
        }

        assert(!table.overflowed);
        assert(table.slots[0].offset == PythonNameSlot.empty_offset);
    }

    fn find(
        table: *PythonNameTable,
        options: *const struct { name: []const u8, source: []const u8 },
    ) ?*PythonNameSlot {
        assert(options.name.len > 0);
        assert(options.source.len <= std.math.maxInt(u32));

        if (options.name.len > std.math.maxInt(u16)) return null;

        const base = std.hash.Fnv1a_32.hash(options.name) & (python_table_slots - 1);

        for (0..python_table_probe_max) |step| {
            const index = (base + @as(u32, @intCast(step))) & (python_table_slots - 1);
            const slot = &table.slots[index];
            if (slot.offset == PythonNameSlot.empty_offset) return null;
            if (slot.length != options.name.len) continue;

            if (std.mem.eql(
                u8,
                options.source[slot.offset .. slot.offset + slot.length],
                options.name,
            )) {
                return slot;
            }
        }

        return null;
    }

    fn get_or_insert(
        table: *PythonNameTable,
        source: []const u8,
        span: Span,
    ) ?*PythonNameSlot {
        assert(span.end() <= source.len);
        assert(span.length > 0);

        if (span.length > std.math.maxInt(u16)) {
            table.overflowed = true;

            return null;
        }

        const name = span.text(source);
        const base = std.hash.Fnv1a_32.hash(name) & (python_table_slots - 1);

        for (0..python_table_probe_max) |step| {
            const index = (base + @as(u32, @intCast(step))) & (python_table_slots - 1);
            const slot = &table.slots[index];

            if (slot.offset == PythonNameSlot.empty_offset) {
                slot.* = .{
                    .flags = 0,
                    .import_last = PythonNameSlot.import_none,
                    .length = @intCast(span.length),
                    .offset = span.offset,
                };

                return slot;
            }

            if (slot.length != span.length) continue;
            if (std.mem.eql(u8, source[slot.offset .. slot.offset + slot.length], name)) {
                return slot;
            }
        }

        table.overflowed = true;

        return null;
    }
};

const PythonTargetMatch = struct {
    starred: bool,
    target: PythonView,
    value: ?PythonView,
};

const Trailer = struct {
    end: u32,
    has_member: bool,
    start: u32,
};

const RustTypeStep = struct {
    depth: u32,
    in_record: bool,
    range: RustResolver.Range,
};

const RustTypeWork = struct {
    count: u32 = 0,
    held: [rust_type_work_max]RustTypeStep = undefined,

    fn append(work: *RustTypeWork, step: *const RustTypeStep) void {
        assert(step.range.first <= step.range.end);
        assert(work.count <= rust_type_work_max);

        if (work.count == rust_type_work_max) return;

        work.held[work.count] = step.*;
        work.count += 1;
    }

    fn follow(
        work: *RustTypeWork,
        step: *const RustTypeStep,
        items: []const RustResolver.Item,
    ) void {
        assert(items.len <= rust_type_work_max);
        assert(step.depth <= alias_chain_max + 1);

        for (items) |item| {
            const follows = switch (item.kind) {
                .alias => step.depth < alias_chain_max,
                .record => !step.in_record,
            };

            if (!follows) continue;

            work.append(&.{
                .depth = step.depth + 1,
                .in_record = step.in_record or item.kind == .record,
                .range = item.range,
            });
        }
    }
};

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

const PythonTail = struct {
    count: u32 = 0,
    segments: [python_path_segment_max][]const u8 = undefined,

    fn append_to(tail: *const PythonTail, builder: *PathBuilder) void {
        assert(tail.count <= python_path_segment_max);
        assert(builder.length <= alias_path_bytes_max);

        for (0..tail.count) |step| {
            builder.append_segment(tail.segments[tail.count - 1 - step]);
        }
    }
};

const ReportedNames = struct {
    count: u32 = 0,
    names: [reported_names_max][]const u8 = undefined,

    fn contains(reported: *const ReportedNames, name: []const u8) bool {
        assert(reported.count <= reported_names_max);
        assert(name.len > 0);

        for (reported.names[0..reported.count]) |held| {
            if (std.mem.eql(u8, held, name)) return true;
        }

        return false;
    }

    fn record(reported: *ReportedNames, name: []const u8) void {
        assert(reported.count <= reported_names_max);
        assert(name.len > 0);

        if (reported.contains(name)) return;
        if (reported.count == reported_names_max) return;

        reported.names[reported.count] = name;
        reported.count += 1;
    }
};

const ResolvedPath = struct {
    imported: bool,
    path: []const u8,
};

const Scope = struct {
    bound: bool = false,
    global: bool = false,
    nonlocal: bool = false,
};

const JsHostCallMode = enum {
    assign,
    define_properties,
    single_key,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Declare variables at the smallest possible scope, and minimize the " ++
                "number of variables in scope, to reduce the probability that variables are " ++
                "misused.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 6: \"Data objects must be declared at the smallest possible " ++
                "level of scope.\"",
        },
    },
    .code = "TS005",
    .default_on = true,
    .description = "Global state is immutable, so no two parts of the program race to own it.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-mutable-globals",
    .severity = .@"error",
    .summary = "Module-level state must not be mutable",
    .url = "",
};

const alias_chain_max: u32 = 4;
const alias_path_bytes_max: u32 = 256;
const alias_word = "as";
const assign_ending_operators = [_][]const u8{ "!==", "&&=", "===", "??=", "||=" };
const async_word = "async";
const binding_words = [_][]const u8{ "as", "class", "def", "del" };
const builtins_module = "builtins";
const class_name_receiver = "cls";

const class_state_message = "the class binds mutable state as {s}; confine it to an instance " ++
    "or a function";

const delete_word = "del";
const expression_depth_max: u32 = 64;
const expression_steps_max: u32 = 256;
const for_word = "for";
const freeze_path = [_][]const u8{ "Object", ".", "freeze" };
const global_word = "global";
const import_errors = [_][]const u8{ "ImportError", "ModuleNotFoundError" };
const import_segments_max: u32 = 16;
const import_word = "import";
const interior_mutable_names = [_][]const u8{ "Cell", "Mutex", "RefCell", "RwLock", "UnsafeCell" };

const js_extra_allocation_functions = [_][]const u8{
    "Buffer.alloc",
    "Buffer.allocUnsafe",
    "Buffer.allocUnsafeSlow",
    "Buffer.concat",
    "Buffer.from",
    "Object.entries",
    "Object.fromEntries",
    "Object.keys",
    "Object.values",
    "structuredClone",
};

const js_immutable_predefined_types = [_][]const u8{
    "bigint",
    "boolean",
    "never",
    "null",
    "number",
    "string",
    "symbol",
    "undefined",
    "void",
};

const js_mutable_receiver_methods = [_][]const u8{
    "add",
    "concat",
    "copyWithin",
    "fill",
    "filter",
    "flat",
    "flatMap",
    "map",
    "reverse",
    "set",
    "slice",
    "sort",
    "toReversed",
    "toSorted",
    "toSpliced",
    "with",
};

const js_object_host_mutators = [_][]const u8{ "assign", "defineProperties", "defineProperty" };
const js_pattern_names_max: u32 = 64;

const js_readonly_generic_types = [_][]const u8{
    "Readonly",
    "ReadonlyArray",
    "ReadonlyMap",
    "ReadonlySet",
};

const js_reflect_host_mutators = [_][]const u8{ "defineProperty", "set" };
const js_target_stack_max: u32 = 64;
const js_target_steps_max: u32 = 256;
const js_type_stack_max: u32 = 32;
const js_type_steps_max: u32 = 128;
const mutable_message = "the global is mutable";
const paren_peel_max: u32 = 32;
const path_dot = '.';
const pytest_marks_name = "pytestmark";
const python_global_declarations_max: u32 = 256;
const python_table_probe_max: u32 = 128;
const python_table_slots: u32 = 1 << 15;
const python_unpack_items_max: u32 = 64;
const rust_type_work_max: u32 = 64;

const python_argument_methods = [_][]const u8{
    "__delitem__",
    "__setitem__",
    "add",
    "append",
    "appendleft",
    "connect",
    "difference_update",
    "discard",
    "extend",
    "extendleft",
    "insert",
    "intersection_update",
    "move_to_end",
    "put",
    "put_nowait",
    "remove",
    "setdefault",
    "subtract",
    "symmetric_difference_update",
    "update",
};

const python_mutable_bare_paths = [_][]const u8{
    "Counter",
    "Counter.fromkeys",
    "OrderedDict",
    "OrderedDict.fromkeys",
    "bytearray",
    "bytearray.fromhex",
    "defaultdict",
    "defaultdict.fromkeys",
    "deque",
    "dict",
    "dict.fromkeys",
    "enumerate",
    "filter",
    "iter",
    "list",
    "map",
    "reversed",
    "set",
    "sorted",
    "zip",
};

const python_mutable_call_paths = [_][]const u8{
    "builtins.bytearray",
    "builtins.bytearray.fromhex",
    "builtins.dict",
    "builtins.dict.fromkeys",
    "builtins.enumerate",
    "builtins.filter",
    "builtins.iter",
    "builtins.list",
    "builtins.map",
    "builtins.reversed",
    "builtins.set",
    "builtins.sorted",
    "builtins.zip",
    "collections.Counter",
    "collections.Counter.fromkeys",
    "collections.OrderedDict",
    "collections.OrderedDict.fromkeys",
    "collections.defaultdict",
    "collections.defaultdict.fromkeys",
    "collections.deque",
};

const python_mutation_methods = [_][]const u8{
    "__delitem__",
    "__setitem__",
    "add",
    "append",
    "appendleft",
    "clear",
    "connect",
    "difference_update",
    "discard",
    "disconnect",
    "extend",
    "extendleft",
    "insert",
    "intersection_update",
    "move_to_end",
    "next",
    "pop",
    "popitem",
    "popleft",
    "put",
    "put_nowait",
    "remove",
    "reset",
    "reverse",
    "rotate",
    "set",
    "setdefault",
    "sort",
    "subtract",
    "symmetric_difference_update",
    "update",
};

const python_mutator_bare_paths = [_][]const u8{
    "anext",
    "delattr",
    "heapify",
    "heappop",
    "heappush",
    "heappushpop",
    "heapreplace",
    "insort",
    "insort_left",
    "insort_right",
    "next",
    "setattr",
    "shuffle",
};

const python_mutator_call_paths = [_][]const u8{
    "bisect.insort",
    "bisect.insort_left",
    "bisect.insort_right",
    "builtins.anext",
    "builtins.delattr",
    "builtins.next",
    "builtins.setattr",
    "heapq.heapify",
    "heapq.heappop",
    "heapq.heappush",
    "heapq.heappushpop",
    "heapq.heapreplace",
    "random.shuffle",
};

const python_path_segment_max: u32 = 8;
const read_only_attribute = "rodata";
const reported_names_max: u32 = 512;
const self_receiver = "self";
const shuffle_method = "shuffle";

const state_message = "the module binds mutable state as {s}; make it a constant or confine it " ++
    "to a function";

const static_attributes = [_][]const u8{ "static", "thread_local" };
const static_keyword = "static";
const target_depth_max: u32 = 64;
const walrus_operator = ":=";

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    const scripted = context.front.language == .javascript or context.front.language == .typescript;

    if (scripted) {
        javascript_module_report(context, sink);

        return;
    }

    if (context.conventions.assignment_declares) {
        if (context.front.language == .python) {
            python_module_report(context, sink);
            python_class_attributes_report(context, sink);

            return;
        }

        odin_module_report(context, sink);

        return;
    }

    var resolver: RustResolver = .{ .context = context };

    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        const interior = interior_mutable_static(context, &resolver, index);
        const bound = binds_a_mutable_object(context, index);
        const flagged = interior or bound;

        if (!flagged) {
            if (!declares_a_global(context, index)) continue;
        }

        if (!interior) {
            if (!top_level(context, index)) continue;
        }

        const head = context.tokens[index].span();

        if (flagged) {
            sink.report(head, mutable_message);

            continue;
        }

        global_report(context, sink, index, head);
    }
}

fn javascript_module_report(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (js_is_declaration_file(context.path)) return;

    var reported: JsReported = .{};

    for (0..context.front.node_count()) |position| {
        const view = context.view(@intCast(position)).javascript;

        switch (view.kind()) {
            .lexical_declaration, .variable_declaration => {
                js_variable_declaration_report(context, sink, view);
            },
            .for_in_statement => js_for_in_report(context, sink, view, &reported),
            .export_statement => js_export_default_report(context, sink, view),
            .field_definition, .public_field_definition => {
                js_static_field_report(context, sink, view);
            },
            .assignment_expression, .augmented_assignment_expression => {
                if (!js_variable_is_module_scope(view)) continue;

                const lhs = view.child_first() orelse continue;

                js_report_module_target(context, sink, lhs, &reported);
            },
            .update_expression => {
                if (!js_variable_is_module_scope(view)) continue;

                const operand = view.child_first() orelse continue;

                js_report_module_target(context, sink, operand, &reported);
            },
            .call_expression => {
                if (!js_variable_is_module_scope(view)) continue;

                js_host_call_report(context, sink, view, &reported.hosts);
            },
            else => {},
        }
    }
}

fn js_is_declaration_file(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    if (std.mem.endsWith(u8, path, ".d.ts")) return true;
    if (std.mem.endsWith(u8, path, ".d.mts")) return true;
    return std.mem.endsWith(u8, path, ".d.cts");
}

fn js_variable_declaration_report(context: *const Context, sink: *Sink, node: JsView) void {
    assert(node.kind() == .lexical_declaration or node.kind() == .variable_declaration);
    assert(node.index() < node.node_count());

    var is_const = false;

    const keyword_position = if (node.kind() == .variable_declaration) blk: {
        if (!js_variable_is_module_scope(node)) return;

        break :blk node.token_first(.var_keyword) orelse return;
    } else blk: {
        if (!js_lexical_is_module_scope(node)) return;

        if (node.token_first(.let_keyword)) |position| break :blk position;

        if (node.token_first(.const_keyword)) |position| {
            is_const = true;

            break :blk position;
        }

        return;
    };

    const keyword_span = node.token_at(keyword_position).span();
    var all_names: JsNames = .{};
    var declarators = node.children_of(.variable_declarator);

    for (0..declarators.remaining) |_| {
        const child = declarators.next() orelse break;
        const declarator = child.as_declarator() orelse continue;
        const target = declarator.target() orelse continue;

        js_collect_pattern_names(target, &all_names);
    }

    if (all_names.count == 0) return;

    if (!is_const) {
        if (all_names.count == 1) {
            sink.report(keyword_span, mutable_message);

            return;
        }

        for (all_names.slice()) |name_span| sink.report(name_span, mutable_message);

        return;
    }

    var each = node.children_of(.variable_declarator);

    for (0..each.remaining) |_| {
        const child = each.next() orelse break;
        const declarator = child.as_declarator() orelse continue;
        const target = declarator.target() orelse continue;
        const value = declarator.value() orelse continue;
        if (target.kind() != .identifier_node) continue;

        if (child.child_first_of(.type_annotation)) |annotation| {
            if (js_type_is_readonly(context, annotation)) continue;
        }

        if (!js_expression_is_mutable(context, value)) continue;

        const anchor = if (all_names.count == 1) keyword_span else target.span();

        sink.report(anchor, mutable_message);
    }
}

fn js_for_in_report(
    context: *const Context,
    sink: *Sink,
    loop: JsView,
    reported: *JsReported,
) void {
    assert(loop.kind() == .for_in_statement);
    assert(loop.index() < loop.node_count());

    if (!js_variable_is_module_scope(loop)) return;

    const target = loop.child_first() orelse return;
    const stop = target.token_start();

    assert(loop.token_start() <= stop);

    var variable_position: ?u32 = null;
    var declared = false;

    for (loop.token_start()..stop) |position| {
        const index: u32 = @intCast(position);

        switch (loop.token_kind(index)) {
            .var_keyword => {
                variable_position = index;
                declared = true;
            },
            .const_keyword, .let_keyword => declared = true,
            .identifier => {
                if (std.mem.eql(u8, context.text(loop.token_at(index)), "using")) {
                    declared = true;
                }
            },
            else => {},
        }
    }

    if (variable_position) |keyword_at| {
        var names: JsNames = .{};

        js_collect_pattern_names(target, &names);

        if (names.count == 0) return;

        if (names.count == 1) {
            sink.report(loop.token_at(keyword_at).span(), mutable_message);

            return;
        }

        for (names.slice()) |name_span| sink.report(name_span, mutable_message);

        return;
    }

    if (!declared) js_report_module_target(context, sink, target, reported);
}

fn js_export_default_report(context: *const Context, sink: *Sink, node: JsView) void {
    assert(node.kind() == .export_statement);
    assert(node.index() < node.node_count());

    const default_position = node.token_first(.default_keyword) orelse return;
    if (!js_lexical_is_module_scope(node)) return;

    const expression = node.child_first() orelse return;
    if (!js_expression_is_mutable(context, expression)) return;

    sink.report(node.token_at(default_position).span(), mutable_message);
}

fn js_static_field_report(context: *const Context, sink: *Sink, field: JsView) void {
    assert(field.kind() == .field_definition or field.kind() == .public_field_definition);
    assert(field.index() < field.node_count());

    if (!field.holds(.static_keyword)) return;
    if (js_field_has_modifier(context, field, "declare")) return;

    const body = field.parent() orelse return;
    if (body.kind() != .class_body) return;

    const class_node = body.parent() orelse return;
    if (!js_variable_is_module_scope(class_node)) return;

    const name_span = js_field_name_span(field) orelse return;

    if (js_field_initializer(field)) |initializer| {
        if (field.child_first_of(.type_annotation)) |annotation| {
            if (js_type_is_readonly(context, annotation)) return;
        }

        if (js_expression_is_mutable(context, initializer)) {
            sink.report(name_span, mutable_message);
        }

        return;
    }

    if (js_field_has_modifier(context, field, "readonly")) return;
    if (js_field_has_modifier(context, field, "abstract")) return;

    sink.report(name_span, mutable_message);
}

fn js_field_has_modifier(context: *const Context, field: JsView, word: []const u8) bool {
    assert(field.kind() == .field_definition or field.kind() == .public_field_definition);
    assert(word.len > 0);

    var positions = field.positions();

    for (0..field.token_end() - field.token_start() + 1) |_| {
        const position = positions.next() orelse return false;
        if (field.token_kind(position) != .identifier) continue;
        if (std.mem.eql(u8, context.text(field.token_at(position)), word)) return true;
    }

    return false;
}

fn js_field_name_span(field: JsView) ?Span {
    assert(field.kind() == .field_definition or field.kind() == .public_field_definition);
    assert(field.index() < field.node_count());

    var children = field.children();

    for (0..field.node_count()) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            .type_annotation => return null,
            else => return child.span(),
        }
    }

    return null;
}

fn js_field_initializer(field: JsView) ?JsView {
    assert(field.kind() == .field_definition or field.kind() == .public_field_definition);
    assert(field.index() < field.node_count());

    const equal = field.token_first(.equal) orelse return null;
    var children = field.children();

    for (0..field.node_count()) |_| {
        const child = children.next() orelse return null;
        if (child.token_start() > equal) return child;
    }

    return null;
}

fn js_lexical_is_module_scope(node: JsView) bool {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..node.node_count()) |_| {
        const parent = current.parent() orelse return true;

        switch (parent.kind()) {
            .program => return true,
            .export_statement, .internal_module, .labeled_statement, .module => current = parent,
            .expression_statement => {
                if (current.kind() != .internal_module) {
                    if (current.kind() != .module) return false;
                }

                current = parent;
            },
            .statement_block => {
                const owner = parent.parent() orelse return false;

                if (owner.kind() != .internal_module) {
                    if (owner.kind() != .module) return false;
                }

                current = parent;
            },
            else => return false,
        }
    }

    assert(current.index() < node.node_count());

    return false;
}

fn js_variable_is_module_scope(node: JsView) bool {
    assert(node.index() < node.node_count());

    var child = node.under_boundary();

    for (0..node.node_count()) |_| {
        const held = child.parent() orelse return true;

        switch (held.kind()) {
            .program => return true,
            .ambient_declaration,
            .arrow_function,
            .class_static_block,
            .function_declaration,
            .function_expression,
            .generator_function,
            .generator_function_declaration,
            .method_definition,
            => return false,
            .field_definition, .public_field_definition => {
                if (held.token_first(.equal)) |equal| {
                    if (child.token_start() > equal) return false;
                }
            },
            else => {},
        }

        child = held.under_boundary();
    }

    assert(child.index() < node.node_count());

    return false;
}

fn js_collect_pattern_names(root: JsView, names: *JsNames) void {
    assert(root.index() < root.node_count());
    assert(names.count <= js_pattern_names_max);

    var stack: [js_target_stack_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..js_target_steps_max) |_| {
        if (count == 0) return;

        count -= 1;

        const current = js_unwrap_expression(stack[count]);

        switch (current.kind()) {
            .identifier_node, .shorthand_property_identifier_pattern => names.push(current.span()),
            .array_pattern, .object_pattern => js_push_children_reversed(&stack, &count, current),
            .pair_pattern => {
                if (current.child_at(1)) |value| js_push_node(&stack, &count, value);
            },
            .assignment_pattern, .object_assignment_pattern, .rest_pattern => {
                if (current.child_first()) |inner| js_push_node(&stack, &count, inner);
            },
            else => {},
        }
    }
}

fn js_report_module_target(
    context: *const Context,
    sink: *Sink,
    root: JsView,
    reported: *JsReported,
) void {
    assert(root.index() < root.node_count());
    assert(reported.hosts.count <= reported_names_max);
    assert(reported.globals.count <= reported_names_max);

    var stack: [js_target_stack_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..js_target_steps_max) |_| {
        if (count == 0) return;

        count -= 1;

        const current = js_unwrap_expression(stack[count]);

        switch (current.kind()) {
            .member_expression, .subscript_expression => {
                if (js_host_member(context, current)) |held| {
                    js_emit_host_store(sink, held, &reported.hosts);
                }
            },
            .identifier_node, .shorthand_property_identifier_pattern => {
                if (js_is_module_implicit_global(context, current)) {
                    js_emit_implicit_global(context, sink, current.span(), &reported.globals);
                }
            },
            .array_pattern, .object_pattern => js_push_children_reversed(&stack, &count, current),
            .pair_pattern => {
                if (current.child_at(1)) |value| js_push_node(&stack, &count, value);
            },
            .assignment_pattern, .object_assignment_pattern, .rest_pattern => {
                if (current.child_first()) |inner| js_push_node(&stack, &count, inner);
            },
            else => {},
        }
    }
}

fn js_is_module_implicit_global(context: *const Context, ident: JsView) bool {
    assert(ident.index() < ident.node_count());
    assert(ident.span().end() <= context.source.len);

    const text = ident.text(context.source);
    if (text.len == 0) return false;
    if (scan.word_listed(context.conventions.global_host_names, text)) return false;

    const semantic = switch (context.front.bindings()) {
        .javascript => |held| held,
        else => return false,
    };

    const span = ident.span();
    if (semantic.reference_bound_named(span) != null) return false;
    if (js_declared_in_ambient_global(context, semantic, text)) return false;

    const references = semantic.reference_slice();

    for (references) |reference| {
        if (reference.name.offset < span.offset) continue;

        if (reference.name.offset > span.offset) {
            if (semantic.references_sorted) break;

            continue;
        }

        if (reference.name.length != span.length) continue;
        if (reference.context != .store) continue;
        return reference.resolution == .unresolved;
    }

    return false;
}

fn js_emit_implicit_global(
    context: *const Context,
    sink: *Sink,
    span: Span,
    reported_globals: *ReportedNames,
) void {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);
    assert(reported_globals.count <= reported_names_max);

    const name = context.span_text(span);
    if (reported_globals.contains(name)) return;

    reported_globals.record(name);
    sink.report(span, mutable_message);
}

fn js_declared_in_ambient_global(
    context: *const Context,
    semantic: *const JsSemantic,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(semantic.scope_count() > 0);

    for (semantic.binding_slice()) |binding| {
        if (!binding.kind.binds_in(.value)) continue;
        if (!std.mem.eql(u8, binding.name.text(context.source), name)) continue;
        if (js_scope_is_declare_global(context, semantic, binding.scope)) return true;
    }

    return false;
}

fn js_scope_is_declare_global(
    context: *const Context,
    semantic: *const JsSemantic,
    scope_index: u32,
) bool {
    assert(scope_index < semantic.scope_count());
    assert(context.front.node_count() <= std.math.maxInt(u32));

    const scope = semantic.scope_at(scope_index);
    if (scope.kind != .ambient) return false;
    if (scope.node >= context.front.node_count()) return false;

    const node = context.view(scope.node).javascript;

    if (node.kind() == .statement_block) {
        const parent = node.parent() orelse return false;
        if (parent.kind() != .ambient_declaration) return false;
        return js_ambient_is_global(context, parent);
    }

    if (node.kind() == .module) {
        const first = node.token_start();
        if (first >= node.token_end()) return false;
        return std.mem.eql(u8, context.text(node.token_at(first)), global_word);
    }

    return false;
}

fn js_ambient_is_global(context: *const Context, ambient: JsView) bool {
    assert(ambient.kind() == .ambient_declaration);
    assert(ambient.token_start() <= ambient.token_end());

    var positions = ambient.positions();

    for (0..ambient.token_end() - ambient.token_start() + 1) |_| {
        const position = positions.next() orelse return false;
        if (ambient.token_kind(position) != .identifier) continue;
        if (std.mem.eql(u8, context.text(ambient.token_at(position)), global_word)) return true;
    }

    return false;
}

fn js_host_call_mode(
    options: *const struct { method_name: []const u8, owner_name: []const u8 },
) ?JsHostCallMode {
    assert(options.owner_name.len > 0);
    assert(options.method_name.len > 0);

    if (std.mem.eql(u8, options.owner_name, "Object")) {
        if (!scan.word_in(&js_object_host_mutators, options.method_name)) return null;
        if (std.mem.eql(u8, options.method_name, "assign")) return .assign;
        if (std.mem.eql(u8, options.method_name, "defineProperties")) return .define_properties;
        return .single_key;
    }

    if (std.mem.eql(u8, options.owner_name, "Reflect")) {
        return if (scan.word_in(&js_reflect_host_mutators, options.method_name))
            .single_key
        else
            null;
    }

    return null;
}

fn js_host_call_report(
    context: *const Context,
    sink: *Sink,
    call_node: JsView,
    reported_hosts: *ReportedNames,
) void {
    assert(call_node.kind() == .call_expression);
    assert(reported_hosts.count <= reported_names_max);

    const call = call_node.as_call() orelse return;
    const callee = js_unwrap_expression(call.callee() orelse return);
    const access = js_member_access(context, callee) orelse return;
    const owner = js_unwrap_expression(access.object);
    if (owner.kind() != .identifier_node) return;
    if (context.front.bindings().reference_bound_named(owner.span()) != null) return;

    const mode = js_host_call_mode(&.{
        .method_name = access.name,
        .owner_name = owner.text(context.source),
    }) orelse return;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return);
    const second = arguments.next();
    const host = no_global_statement.js_host_anchor(context, first) orelse return;

    switch (mode) {
        .single_key => {
            const name = if (second) |held|
                js_static_string_text(context, js_unwrap_expression(held))
            else
                null;

            js_emit_host_store(sink, .{ .host = host, .name = name }, reported_hosts);
        },
        .define_properties => {
            const properties = second orelse {
                js_emit_host_store(sink, .{ .host = host, .name = null }, reported_hosts);

                return;
            };

            js_emit_object_source_keys(context, sink, host, properties, reported_hosts);
        },
        .assign => {
            const source_first = second orelse return;

            js_emit_object_source_keys(context, sink, host, source_first, reported_hosts);

            for (0..arguments.remaining) |_| {
                const source_next = arguments.next() orelse break;

                js_emit_object_source_keys(
                    context,
                    sink,
                    host,
                    source_next,
                    reported_hosts,
                );
            }
        },
    }
}

fn js_emit_object_source_keys(
    context: *const Context,
    sink: *Sink,
    host: Span,
    source_expression: JsView,
    reported_hosts: *ReportedNames,
) void {
    assert(host.length > 0);
    assert(reported_hosts.count <= reported_names_max);
    assert(source_expression.span().end() <= context.source.len);

    const source = js_unwrap_expression(source_expression);

    if (source.kind() != .object) {
        js_emit_host_store(sink, .{ .host = host, .name = null }, reported_hosts);

        return;
    }

    var children = source.children();

    for (0..source.node_count()) |_| {
        const property = children.next() orelse break;

        switch (property.kind()) {
            .pair => {
                const key = property.child_first();
                const name = if (key) |held| js_object_key_name(context, held) else null;

                js_emit_host_store(sink, .{ .host = host, .name = name }, reported_hosts);
            },
            .shorthand_property_identifier, .identifier_node => {
                js_emit_host_store(
                    sink,
                    .{ .host = host, .name = property.text(context.source) },
                    reported_hosts,
                );
            },
            .method_definition => {
                const name = js_method_property_name(context, property);

                js_emit_host_store(sink, .{ .host = host, .name = name }, reported_hosts);
            },
            .spread_element => {
                js_emit_host_store(sink, .{ .host = host, .name = null }, reported_hosts);
            },
            else => {},
        }
    }
}

fn js_object_key_name(context: *const Context, key: JsView) ?[]const u8 {
    assert(key.index() < key.node_count());
    assert(key.span().end() <= context.source.len);

    return switch (key.kind()) {
        .identifier_node, .number_node, .property_identifier => key.text(context.source),
        .string_node, .template_string => js_static_string_text(context, key),
        .computed_property_name => blk: {
            const inner = js_unwrap_expression(key.child_first() orelse break :blk null);
            if (inner.kind() == .number_node) break :blk inner.text(context.source);
            break :blk js_static_string_text(context, inner);
        },
        else => null,
    };
}

fn js_method_property_name(context: *const Context, method: JsView) ?[]const u8 {
    assert(method.kind() == .method_definition);
    assert(method.index() < method.node_count());

    var children = method.children();

    for (0..method.node_count()) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            else => return js_object_key_name(context, child),
        }
    }

    return null;
}

fn js_emit_host_store(
    sink: *Sink,
    store: JsHostMember,
    reported_hosts: *ReportedNames,
) void {
    assert(store.host.length > 0);
    assert(reported_hosts.count <= reported_names_max);

    if (store.name) |name| {
        if (name.len > 0) {
            if (reported_hosts.contains(name)) return;

            reported_hosts.record(name);
        }
    }

    sink.report(store.host, mutable_message);
}

fn js_host_member(context: *const Context, expression: JsView) ?JsHostMember {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const target = js_unwrap_expression(expression);
    const member = target.as_member() orelse return null;
    const object = js_unwrap_expression(member.object() orelse return null);
    const host = no_global_statement.js_host_anchor(context, object) orelse return null;
    const property = member.property() orelse return .{ .host = host, .name = null };

    const name: ?[]const u8 = if (target.kind() == .member_expression)
        switch (property.kind()) {
            .identifier_node, .property_identifier => property.text(context.source),
            else => null,
        }
    else
        js_static_string_text(context, js_unwrap_expression(property));

    return .{ .host = host, .name = name };
}

fn js_expression_is_mutable(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var pending: [expression_depth_max]JsExprWork = undefined;
    var count: u32 = 1;

    pending[0] = .{ .cast_mutable = false, .view = root };

    for (0..expression_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const item = pending[count];
        const current = js_unwrap_non_cast(item.view);

        switch (current.kind()) {
            .array, .new_expression, .object => return true,
            .regex_node => if (js_regex_is_stateful(context, current)) return true,
            .as_expression => js_push_as_expression(context, &pending, &count, item, current),
            .type_assertion => js_push_type_assertion(context, &pending, &count, item, current),
            .call_expression => {
                const call = current.as_call() orelse continue;
                if (js_is_object_freeze_call(context, call)) continue;
                if (js_is_allocation_call(context, call)) return true;

                if (js_mutable_chain_receiver(context, call)) |receiver| {
                    js_push_expression_work(&pending, &count, .{
                        .cast_mutable = item.cast_mutable,
                        .view = receiver,
                    });
                }
            },
            .ternary_expression => {
                if (current.child_at(1)) |branch_then| {
                    js_push_expression_work(&pending, &count, .{
                        .cast_mutable = item.cast_mutable,
                        .view = branch_then,
                    });
                }

                if (current.child_at(2)) |branch_else| {
                    js_push_expression_work(&pending, &count, .{
                        .cast_mutable = item.cast_mutable,
                        .view = branch_else,
                    });
                }
            },
            .binary_expression => {
                js_push_logical_operands(&pending, &count, current, item.cast_mutable);
            },
            .sequence_expression => {
                if (current.children().last()) |last| {
                    js_push_expression_work(&pending, &count, .{
                        .cast_mutable = item.cast_mutable,
                        .view = last,
                    });
                }
            },
            else => {},
        }
    }

    return false;
}

fn js_push_as_expression(
    context: *const Context,
    pending: *[expression_depth_max]JsExprWork,
    count: *u32,
    item: JsExprWork,
    current: JsView,
) void {
    assert(current.kind() == .as_expression);
    assert(count.* <= expression_depth_max);

    const inner = current.child_first() orelse return;
    const is_readonly = if (current.child_at(1)) |type_node|
        js_type_is_readonly(context, type_node)
    else
        current.holds(.const_keyword);

    if (is_readonly) {
        if (!item.cast_mutable) return;
    }

    js_push_expression_work(pending, count, .{ .cast_mutable = !is_readonly, .view = inner });
}

fn js_push_type_assertion(
    context: *const Context,
    pending: *[expression_depth_max]JsExprWork,
    count: *u32,
    item: JsExprWork,
    current: JsView,
) void {
    assert(current.kind() == .type_assertion);
    assert(count.* <= expression_depth_max);

    var children = current.children();
    const first = children.next() orelse return;
    const second = children.next();

    if (second) |inner| {
        const is_readonly = js_type_is_readonly(context, first);

        if (is_readonly) {
            if (!item.cast_mutable) return;
        }

        js_push_expression_work(pending, count, .{ .cast_mutable = !is_readonly, .view = inner });

        return;
    }

    if (current.holds(.const_keyword)) {
        if (!item.cast_mutable) return;
    }

    js_push_expression_work(pending, count, .{ .cast_mutable = item.cast_mutable, .view = first });
}

fn js_unwrap_non_cast(root: JsView) JsView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..paren_peel_max) |_| {
        switch (current.kind()) {
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse break,
            else => break,
        }
    }

    assert(current.index() >= root.index());

    return current;
}

fn js_push_expression_work(
    pending: *[expression_depth_max]JsExprWork,
    count: *u32,
    item: JsExprWork,
) void {
    assert(count.* <= expression_depth_max);
    assert(item.view.index() < item.view.node_count());

    if (count.* >= expression_depth_max) return;

    pending[count.*] = item;
    count.* += 1;
}

fn js_push_logical_operands(
    pending: *[expression_depth_max]JsExprWork,
    count: *u32,
    binary: JsView,
    cast_mutable: bool,
) void {
    assert(binary.kind() == .binary_expression);
    assert(count.* <= expression_depth_max);

    var positions = binary.positions();

    for (0..binary.token_end() - binary.token_start() + 1) |_| {
        const position = positions.next() orelse return;

        switch (binary.token_kind(position)) {
            .bar_bar, .question_question => {
                if (binary.child_at(0)) |left| {
                    js_push_expression_work(pending, count, .{
                        .cast_mutable = cast_mutable,
                        .view = left,
                    });
                }

                if (binary.child_at(1)) |right| {
                    js_push_expression_work(pending, count, .{
                        .cast_mutable = cast_mutable,
                        .view = right,
                    });
                }

                return;
            },
            .ampersand_ampersand => {
                if (binary.child_at(1)) |right| {
                    js_push_expression_work(pending, count, .{
                        .cast_mutable = cast_mutable,
                        .view = right,
                    });
                }

                return;
            },
            else => {},
        }
    }
}

fn js_mutable_chain_receiver(context: *const Context, call: JsCall) ?JsView {
    assert(call.view.kind() == .call_expression);
    assert(context.source.len <= std.math.maxInt(u32));

    const callee = js_unwrap_expression(call.callee() orelse return null);
    const access = js_member_access(context, callee) orelse return null;
    if (!scan.word_in(&js_mutable_receiver_methods, access.name)) return null;
    return access.object;
}

fn js_type_is_readonly(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var stack: [js_type_stack_max]JsView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..js_type_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = stack[count];

        switch (current.kind()) {
            .parenthesized_type, .type_annotation, .type_arguments => {
                const inner = current.child_first() orelse return current.holds(.const_keyword);
                if (count >= js_type_stack_max) return false;

                stack[count] = inner;
                count += 1;
            },
            .readonly_type, .literal_type => {},
            .predefined_type => {
                if (!scan.word_in(
                    &js_immutable_predefined_types,
                    scan.trim_ascii(current.text(context.source)),
                )) return false;
            },
            .generic_type => {
                const head = current.child_first() orelse return false;
                if (!scan.word_in(&js_readonly_generic_types, head.text(context.source))) {
                    return false;
                }
            },
            .identifier_node, .type_identifier => {
                if (!std.mem.eql(u8, current.text(context.source), "const")) return false;
            },
            .object_type => {
                if (!js_object_type_is_readonly(context, current)) return false;
            },
            .union_type => {
                var children = current.children();
                var pushed: u32 = 0;

                for (0..current.node_count()) |_| {
                    const arm = children.next() orelse break;
                    if (count >= js_type_stack_max) return false;

                    stack[count] = arm;
                    count += 1;
                    pushed += 1;
                }

                if (pushed == 0) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn js_object_type_is_readonly(context: *const Context, object_type: JsView) bool {
    assert(object_type.kind() == .object_type);
    assert(object_type.index() < object_type.node_count());

    var children = object_type.children();
    var member_count: u32 = 0;

    for (0..object_type.node_count()) |_| {
        const member = children.next() orelse break;

        switch (member.kind()) {
            .index_signature, .property_signature => {
                if (!js_node_has_readonly(context, member)) return false;

                member_count += 1;
            },
            else => return false,
        }
    }

    return member_count > 0;
}

fn js_node_has_readonly(context: *const Context, node: JsView) bool {
    assert(node.index() < node.node_count());
    assert(node.token_start() <= node.token_end());

    var positions = node.positions();

    for (0..node.token_end() - node.token_start() + 1) |_| {
        const position = positions.next() orelse return false;
        if (node.token_kind(position) != .identifier) continue;
        if (std.mem.eql(u8, context.text(node.token_at(position)), "readonly")) return true;
    }

    return false;
}

fn js_regex_is_stateful(context: *const Context, regex: JsView) bool {
    assert(regex.kind() == .regex_node);
    assert(regex.span().end() <= context.source.len);

    const text = regex.text(context.source);
    const slash = std.mem.findScalarLast(u8, text, '/') orelse return false;
    const flags = text[slash + 1 ..];

    for (flags) |byte| {
        if (byte == 'g') return true;
        if (byte == 'y') return true;
    }

    return false;
}

fn js_is_object_freeze_call(context: *const Context, call: JsCall) bool {
    assert(call.view.kind() == .call_expression);
    assert(context.source.len <= std.math.maxInt(u32));

    const callee = js_unwrap_expression(call.callee() orelse return false);
    const access = js_member_access(context, callee) orelse return false;
    const object = js_unwrap_expression(access.object);
    if (object.kind() != .identifier_node) return false;
    if (!std.mem.eql(u8, object.text(context.source), "Object")) return false;
    return std.mem.eql(u8, access.name, "freeze");
}

fn js_is_allocation_call(context: *const Context, call: JsCall) bool {
    assert(call.view.kind() == .call_expression);
    assert(context.source.len <= std.math.maxInt(u32));

    const callee = js_unwrap_expression(call.callee() orelse return false);

    if (callee.kind() == .identifier_node) {
        const name = callee.text(context.source);
        if (scan.word_listed(context.conventions.allocation_functions, name)) return true;
        return scan.word_in(&js_extra_allocation_functions, name);
    }

    const access = js_member_access(context, callee) orelse return false;
    const object = js_unwrap_expression(access.object);
    if (object.kind() != .identifier_node) return false;

    var builder: PathBuilder = .{};

    builder.append_segment(object.text(context.source));
    builder.append_segment(access.name);

    const path = builder.slice() orelse return false;
    if (scan.word_listed(context.conventions.allocation_functions, path)) return true;
    return scan.word_in(&js_extra_allocation_functions, path);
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

    return .{ .name = name, .object = object };
}

fn js_static_string_text(context: *const Context, node: JsView) ?[]const u8 {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    return switch (node.kind()) {
        .string_node => safety.unquoted(node.text(context.source)),
        .template_string => if (node.child_first_of(.template_substitution) == null)
            safety.unquoted(node.text(context.source))
        else
            null,
        else => null,
    };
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

fn js_push_node(stack: *[js_target_stack_max]JsView, count: *u32, node: JsView) void {
    assert(count.* <= js_target_stack_max);
    assert(node.index() < node.node_count());

    if (count.* >= js_target_stack_max) return;

    stack[count.*] = node;
    count.* += 1;
}

fn js_push_children_reversed(
    stack: *[js_target_stack_max]JsView,
    count: *u32,
    parent: JsView,
) void {
    assert(count.* <= js_target_stack_max);
    assert(parent.index() < parent.node_count());

    var items: [js_target_stack_max]JsView = undefined;
    var total: u32 = 0;
    var children = parent.children();

    for (0..js_target_stack_max) |_| {
        const child = children.next() orelse break;

        items[total] = child;
        total += 1;
    }

    for (0..total) |step| {
        js_push_node(stack, count, items[total - 1 - step]);
    }
}

fn global_report(context: *const Context, sink: *Sink, index: u32, head: Span) void {
    assert(index < context.tokens.len);
    assert(head.offset <= context.tokens[index].offset);

    const next = context.significant_after(index) orelse return;

    if (context.tokens[next].is_punctuation(.paren_open)) {
        group_report(context, sink, .{ .keyword = index, .open = next });

        return;
    }

    if (context.front.language == .go) {
        go_variable_list_report(context, sink, index, head);

        return;
    }

    const end = declaration_end(context, index + 1);
    const name = name_after(context, .{ .end = end, .index = index }) orelse return;
    if (support.names_the_discard(context, name)) return;

    sink.report(head, mutable_message);
}

fn go_variable_list_report(context: *const Context, sink: *Sink, index: u32, head: Span) void {
    assert(context.front.language == .go);
    assert(index < context.tokens.len);
    assert(head.end() <= context.source.len);

    const end = declaration_end(context, index + 1);
    var names: [js_pattern_names_max]u32 = undefined;
    var count: u32 = 0;
    var cursor = index + 1;

    for (0..js_pattern_names_max) |_| {
        const ident = stream.significant_next(
            context.tokens,
            .{ .from = cursor, .until = end },
        ) orelse break;

        if (context.tokens[ident].kind != .identifier) break;

        names[count] = ident;
        count += 1;

        const separator = stream.significant_next(
            context.tokens,
            .{ .from = ident + 1, .until = end },
        ) orelse break;

        if (!context.tokens[separator].is_punctuation(.comma)) break;

        cursor = separator + 1;
    }

    if (count == 0) return;

    for (names[0..count]) |token_index| {
        const token = context.tokens[token_index];
        if (support.names_the_discard(context, context.text(token))) continue;

        const span = if (count == 1) head else token.span();

        sink.report(span, mutable_message);
    }
}

fn go_line_continues(context: *const Context, options: struct { floor: u32, newline: u32 }) bool {
    assert(options.floor < options.newline);
    assert(options.newline < context.tokens.len);

    var cursor = options.newline;

    for (0..options.newline - options.floor) |_| {
        cursor -= 1;

        const token = context.tokens[cursor];
        if (token.kind == .comment) continue;
        if (token.kind == .newline) return false;

        return switch (token.kind) {
            .identifier, .number, .string, .block_end => false,
            .keyword => |keyword| switch (keyword) {
                .@"break", .@"continue", .@"return" => false,
                else => true,
            },
            .punctuation => |punctuation| switch (punctuation) {
                .bracket_close, .paren_close, .semicolon => false,
                .other => blk: {
                    const text = context.text(token);
                    if (std.mem.eql(u8, text, "++")) break :blk false;
                    if (std.mem.eql(u8, text, "--")) break :blk false;
                    break :blk true;
                },
                else => true,
            },
            .block_start => true,
            .comment, .newline => unreachable,
        };
    }

    return false;
}

fn binds_a_mutable_object(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.conventions.constants_bind_objects) return false;
    if (!context.tokens[index].is_keyword(.constant)) return false;

    const end = declaration_end(context, index + 1);
    const assign = assign_within(context, .{ .end = end, .start = index + 1 }) orelse return false;
    const value = context.tokens[assign + 1 .. end];

    assert(assign < end);

    if (value.len == 0) return false;

    const first = value[0];
    if (first.is_punctuation(.bracket_open)) return true;
    if (first.kind == .block_start) return true;
    if (freezes(context, value)) return false;
    if (allocates_at(context, value)) return true;
    if (!std.mem.eql(u8, context.text(first), "new")) return false;
    return allocates_at(context, value[1..]);
}

fn assign_within(context: *const Context, options: struct { end: u32, start: u32 }) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens[options.start..options.end];

    const assign: u32 = for (tokens, options.start..) |token, offset| {
        if (token.is_punctuation(.assign)) break @intCast(offset);
        if (ends_in_an_assign(context, token)) break @intCast(offset);
    } else return null;

    assert(assign >= options.start);
    assert(assign < options.end);

    return assign;
}

fn ends_in_an_assign(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .punctuation) return false;

    const ends = scan.word_in(&assign_ending_operators, context.text(token));

    if (ends) assert(token.length == 3);

    return ends;
}

fn allocates_at(context: *const Context, value: []const Token) bool {
    if (value.len < 2) return false;

    const first = value[0];

    assert(value.len >= 2);
    assert(first.end() <= context.source.len);

    if (first.kind != .identifier) return false;

    const name = context.text(first);
    if (!scan.word_listed(context.conventions.allocation_functions, name)) return false;

    const open = type_arguments_end(value) orelse return false;

    assert(open >= 1);
    assert(open < value.len);

    return value[open].is_punctuation(.paren_open);
}

fn type_arguments_end(value: []const Token) ?u32 {
    assert(value.len >= 2);
    assert(value.len <= std.math.maxInt(u32));

    if (!value[1].is_punctuation(.less)) return 1;

    var depth: u32 = 0;

    for (value[1..], 1..) |token, offset| {
        if (token.is_punctuation(.less)) depth += 1;
        if (!token.is_punctuation(.greater)) continue;

        assert(depth > 0);

        depth -= 1;

        if (depth == 0) {
            if (offset + 1 == value.len) return null;

            const open: u32 = @intCast(offset + 1);

            assert(open > 1);
            assert(open < value.len);

            return open;
        }
    }

    return null;
}

fn freezes(context: *const Context, value: []const Token) bool {
    if (value.len < freeze_path.len) return false;

    assert(value.len >= freeze_path.len);
    assert(value[0].end() <= context.source.len);

    for (freeze_path, value[0..freeze_path.len]) |expected, token| {
        if (!std.mem.eql(u8, context.text(token), expected)) return false;
    }

    return true;
}

fn declaration_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    var depth: u32 = 0;

    const end: u32 = end: for (context.tokens[start..], start..) |token, offset| {
        if (depth == 0) {
            if (token.kind == .newline) break :end @intCast(offset);
            if (token.is_punctuation(.semicolon)) break :end @intCast(offset);
        }

        if (token.closes_a_group_or_block()) {
            if (depth == 0) break :end @intCast(offset);

            depth -= 1;
        }

        if (token.opens_a_group_or_block()) depth += 1;
    } else @intCast(context.tokens.len);

    assert(end >= start);
    assert(end <= context.tokens.len);

    return end;
}

fn declares_a_global(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!token.is_keyword(.mutable)) return false;

    const text = context.text(token);

    assert(text.len > 0);

    if (std.mem.eql(u8, text, "let")) return true;
    if (std.mem.eql(u8, text, "var")) return true;
    if (index == 0) return false;

    const before = context.tokens[index - 1];
    if (!before.is_keyword(.constant)) return false;
    return !std.mem.eql(u8, context.text(before), static_keyword);
}

fn interior_mutable_static(context: *const Context, resolver: *RustResolver, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!token.is_keyword(.constant)) return false;
    if (!std.mem.eql(u8, context.text(token), static_keyword)) return false;

    const next = index + 1;

    if (next < context.tokens.len) {
        if (context.tokens[next].is_keyword(.mutable)) return true;
    }

    resolver.prepare();

    const annotation = resolver.annotation_of(next) orelse return false;
    return type_is_interior_mutable(resolver, &annotation);
}

fn type_is_interior_mutable(
    resolver: *const RustResolver,
    annotation: *const RustResolver.Range,
) bool {
    assert(annotation.first <= annotation.end);
    assert(annotation.end <= resolver.context.tokens.len);

    var pending: RustTypeWork = .{};

    pending.append(&.{ .depth = 0, .in_record = false, .range = annotation.* });

    for (0..rust_type_work_max) |position| {
        if (position >= pending.count) break;

        const step = pending.held[position];
        var paths = resolver.paths_in(&step.range);

        for (step.range.first..step.range.end) |_| {
            const path = paths.next() orelse break;

            switch (resolver.resolve(&path)) {
                .foreign => |foreign| if (names_interior_mutability(foreign.last())) return true,
                .items => |items| pending.follow(&step, items.slice()),
                .declared, .member, .module, .value => {},
            }
        }
    }

    return false;
}

fn names_interior_mutability(name: []const u8) bool {
    assert(name.len > 0);

    if (std.mem.startsWith(u8, name, "Atomic")) return true;
    return scan.word_in(&interior_mutable_names, name);
}

fn name_after(context: *const Context, options: struct { end: u32, index: u32 }) ?[]const u8 {
    assert(options.index < options.end);
    assert(options.end <= context.tokens.len);

    for (context.tokens[options.index + 1 .. options.end]) |token| {
        if (token.kind == .identifier) return context.text(token);
    }

    return null;
}

fn group_names(context: *const Context, options: struct { close: u32, open: u32 }) GroupNames {
    assert(options.open < options.close);
    assert(context.tokens[options.open].is_punctuation(.paren_open));

    const inner = context.pairs.depth_of(options.open) + 1;

    return .{
        .close = options.close,
        .context = context,
        .inner = inner,
        .offset = options.open + 1,
        .open = options.open,
    };
}

fn group_report(
    context: *const Context,
    sink: *Sink,
    bounds: struct { keyword: u32, open: u32 },
) void {
    assert(bounds.keyword < bounds.open);
    assert(bounds.open < context.tokens.len);

    const close = context.pairs.partner_of(bounds.open) orelse @as(
        u32,
        @intCast(context.tokens.len),
    );

    assert(context.tokens[bounds.open].is_punctuation(.paren_open));
    assert(close > bounds.open);

    var counted = group_names(context, .{ .close = close, .open = bounds.open });
    var count: u32 = 0;

    for (bounds.open..close) |_| {
        _ = counted.next() orelse break;

        count += 1;
    }

    const head = context.tokens[bounds.keyword].span();
    var names = group_names(context, .{ .close = close, .open = bounds.open });

    for (0..count) |_| {
        const index = names.next().?;
        const token = context.tokens[index];
        if (support.names_the_discard(context, context.text(token))) continue;

        const span = if (count == 1) head else token.span();

        sink.report(span, mutable_message);
    }
}

fn python_module_report(context: *const Context, sink: *Sink) void {
    assert(context.conventions.assignment_declares);
    assert(context.front.language == .python);

    var table: PythonNameTable = undefined;

    table.clear();
    python_collect_semantic_bindings(context, &table);
    python_collect_module_ast_bindings(context, &table);
    python_collect_module_mutations(context, &table);
    python_emit_module_bindings(context, sink, &table);
    python_emit_definitions(context, sink, &table);
}

fn python_emit_definitions(
    context: *const Context,
    sink: *Sink,
    table: *PythonNameTable,
) void {
    assert(context.front.language == .python);
    assert(context.source.len <= std.math.maxInt(u32));

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return,
    };

    for (semantic.binding_slice()) |binding| {
        if (binding.scope != 0) continue;
        if (binding.extension.flags.redirected) continue;

        switch (binding.kind) {
            .class_definition, .import, .import_from, .submodule_import => {},
            .function_definition => if (binding.extension.flags.overload) continue,
            else => continue,
        }

        const name = binding.name.text(context.source);
        if (name.len == 0) continue;
        if (support.names_the_discard(context, name)) continue;
        if (binding.node >= context.front.node_count()) continue;

        const slot = table.find(&.{ .name = name, .source = context.source }) orelse continue;
        if (slot.is_reported()) continue;

        if (!slot.is_global_rebound()) {
            if (slot.binding_count() < 2) continue;
        }

        const node = context.view(binding.node).python;

        switch (python_module_position(context, node, false)) {
            .conditional, .unconditional => {},
            .import_fallback, .not_module => continue,
        }

        slot.mark_reported();

        sink.report_formatted(binding.name, state_message, .{
            scan.utf8_or(&.{ .bytes = name, .fallback = "the call" }),
        });
    }
}

fn python_collect_semantic_bindings(context: *const Context, table: *PythonNameTable) void {
    assert(context.front.language == .python);
    assert(!table.overflowed);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return,
    };

    if (semantic.scope_count() == 0) return;

    var globals: PythonGlobalDecls = .{};

    for (semantic.binding_slice()) |binding| {
        if (binding.kind == .global) {
            globals.push(.{ .name = binding.name, .scope = binding.scope });

            continue;
        }

        if (binding.scope != 0) continue;

        if (binding.extension.flags.redirected) {
            if (binding.kind == .annotation) continue;

            if (table.get_or_insert(context.source, binding.name)) |slot| {
                slot.mark_global_rebound();
            }

            continue;
        }

        switch (binding.kind) {
            .class_definition, .import, .import_from, .submodule_import => {},
            .function_definition => if (binding.extension.flags.overload) continue,
            else => continue,
        }

        if (binding.node >= context.front.node_count()) continue;

        const node = context.view(binding.node).python;
        if (python_module_position(context, node, false) != .unconditional) continue;

        if (table.get_or_insert(context.source, binding.name)) |slot| {
            if (!python_repeats_import(context, slot, node)) slot.increment_binding();
        }
    }

    if (globals.count == 0) return;

    python_mark_global_rebinds(context, semantic, &globals, table);
}

fn python_repeats_import(
    context: *const Context,
    slot: *PythonNameSlot,
    node: PythonView,
) bool {
    assert(slot.offset != PythonNameSlot.empty_offset);
    assert(node.node < node.node_count());

    if (node.kind() != .alias) return false;

    const previous = slot.import_last;

    slot.import_last = node.index();

    if (previous == PythonNameSlot.import_none) return false;

    const held = context.view(previous).python;

    return python_imports_equal(context, .{ .left = held, .right = node });
}

fn python_imports_equal(
    context: *const Context,
    options: struct { left: PythonView, right: PythonView },
) bool {
    assert(options.left.kind() == .alias);
    assert(options.right.kind() == .alias);

    var left_storage: [import_segments_max]Span = undefined;
    var right_storage: [import_segments_max]Span = undefined;
    const left = python_import_path(options.left, &left_storage) orelse return false;
    const right = python_import_path(options.right, &right_storage) orelse return false;

    if (left.level != right.level) return false;
    if (left.segments.len != right.segments.len) return false;

    for (left.segments, right.segments) |held, wanted| {
        if (!std.mem.eql(u8, context.span_text(held), context.span_text(wanted))) return false;
    }

    return true;
}

fn python_import_path(alias_node: PythonView, storage: *[import_segments_max]Span) ?PythonImport {
    assert(alias_node.kind() == .alias);
    assert(storage.len == import_segments_max);

    const alias = alias_node.as_alias() orelse return null;
    const parent = alias_node.parent() orelse return null;
    const import = parent.as_import() orelse return null;
    var segments: scylla.ArrayType(Span) = .init_storage(storage);

    if (import.view.kind() == .import_from) {
        import.module_segments(&segments) catch |err| switch (err) {
            error.Truncated => return null,
        };
    }

    alias.name_segments(&segments) catch |err| switch (err) {
        error.Truncated => return null,
    };

    const held = segments.const_slice();
    if (held.len == 0) return null;

    if (import.view.kind() == .import_from) return .{ .level = import.level(), .segments = held };
    if (alias.asname_token() != null) return .{ .level = 0, .segments = held };

    return .{ .level = 0, .segments = held[0..1] };
}

fn python_mark_global_rebinds(
    context: *const Context,
    semantic: *const PythonSemantic,
    globals: *const PythonGlobalDecls,
    table: *PythonNameTable,
) void {
    assert(globals.count > 0);
    assert(semantic.scope_count() > 0);

    for (semantic.binding_slice()) |binding| {
        if (binding.scope == 0) continue;
        if (binding.kind != .deletion) continue;

        const name = binding.name.text(context.source);

        if (!globals.contains(binding.scope, &.{ .name = name, .source = context.source })) {
            continue;
        }

        if (table.get_or_insert(context.source, binding.name)) |slot| {
            slot.mark_global_rebound();
        }
    }

    for (semantic.reference_slice()) |reference| {
        if (reference.scope == 0) continue;

        switch (reference.context) {
            .delete, .store => {},
            .load => continue,
        }

        const name = reference.name.text(context.source);

        if (!globals.contains(reference.scope, &.{ .name = name, .source = context.source })) {
            continue;
        }

        if (table.get_or_insert(context.source, reference.name)) |slot| {
            slot.mark_global_rebound();
        }
    }
}

fn python_collect_module_ast_bindings(context: *const Context, table: *PythonNameTable) void {
    assert(context.front.language == .python);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    for (0..context.front.node_count()) |position| {
        const node = context.view(@intCast(position)).python;

        switch (node.kind()) {
            .ann_assign, .assign => {
                const standing = python_module_position(context, node, false);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const assign = node.as_assign() orelse continue;
                if (assign.value() == null) continue;

                var targets = assign.targets();

                for (0..node.node_count()) |_| {
                    const target = targets.next() orelse break;

                    python_register_target_names(
                        context,
                        table,
                        target,
                        standing == .unconditional,
                    );
                }
            },
            .aug_assign => {
                const standing = python_module_position(context, node, false);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = peel_parens(node.child_first() orelse continue);
                if (target.kind() != .name_node) continue;

                python_register_single_name(context, table, target, true);
            },
            .async_for, .@"for" => {
                const standing = python_module_position(context, node, false);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = node.child_first() orelse continue;

                python_register_target_names(context, table, target, standing == .unconditional);
            },
            .with_item => {
                const standing = python_module_position(context, node, false);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = node.child_at(1) orelse continue;

                python_register_target_names(context, table, target, standing == .unconditional);
            },
            .named_expr => {
                const standing = python_module_position(context, node, true);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = node.child_first() orelse continue;

                python_register_target_names(context, table, target, standing == .unconditional);
            },
            else => {},
        }
    }
}

fn python_register_single_name(
    context: *const Context,
    table: *PythonNameTable,
    target: PythonView,
    unconditional: bool,
) void {
    assert(target.kind() == .name_node);
    assert(context.front.language == .python);

    const name = target.text(context.source);
    if (name.len == 0) return;
    if (support.names_the_discard(context, name)) return;

    const slot = table.get_or_insert(context.source, target.span()) orelse return;
    if (unconditional) slot.increment_binding();
}

fn python_register_target_names(
    context: *const Context,
    table: *PythonNameTable,
    root: PythonView,
    unconditional: bool,
) void {
    assert(root.node < root.node_count());
    assert(context.front.language == .python);

    var stack: [expression_depth_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..expression_steps_max) |_| {
        if (count == 0) return;

        count -= 1;

        const current = peel_parens(stack[count]);

        switch (current.kind()) {
            .name_node => python_register_single_name(context, table, current, unconditional),
            .list, .starred, .tuple => push_children(&stack, &count, current),
            else => {},
        }
    }
}

fn python_collect_module_mutations(context: *const Context, table: *PythonNameTable) void {
    assert(context.front.language == .python);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        if (token.kind != .identifier) continue;
        if (follows_a_dot(context, index)) continue;

        const name = context.text(token);
        const slot = table.find(&.{ .name = name, .source = context.source }) orelse continue;
        if (slot.is_mutated()) continue;
        if (!mutates_at(context, index)) continue;

        if (context.function_at(token.offset)) |function| {
            if (!python_resolves_to_module(context, token, function, name)) continue;
        } else {
            if (!python_module_token_resolves(context, token)) continue;
        }

        slot.mark_mutated();
    }
}

fn python_emit_module_bindings(
    context: *const Context,
    sink: *Sink,
    table: *PythonNameTable,
) void {
    assert(context.front.language == .python);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    for (0..context.front.node_count()) |position| {
        const node = context.view(@intCast(position)).python;

        switch (node.kind()) {
            .ann_assign, .assign => python_emit_assign(context, sink, table, node),
            .aug_assign => python_emit_aug_assign(context, sink, table, node),
            .async_for, .@"for" => {
                const standing = python_module_position(context, node, false);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = node.child_first() orelse continue;

                python_emit_target_against_value(context, sink, table, &.{
                    .target = target,
                    .value = null,
                });
            },
            .with_item => {
                const standing = python_module_position(context, node, false);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = node.child_at(1) orelse continue;

                python_emit_target_against_value(context, sink, table, &.{
                    .target = target,
                    .value = null,
                });
            },
            .named_expr => {
                const standing = python_module_position(context, node, true);
                if (standing == .not_module) continue;
                if (standing == .import_fallback) continue;

                const target = node.child_first() orelse continue;

                python_emit_target_against_value(context, sink, table, &.{
                    .target = target,
                    .value = node.child_at(1),
                });
            },
            else => {},
        }
    }
}

fn python_emit_assign(
    context: *const Context,
    sink: *Sink,
    table: *PythonNameTable,
    node: PythonView,
) void {
    assert(node.kind() == .assign or node.kind() == .ann_assign);
    assert(context.front.language == .python);

    const position = python_module_position(context, node, false);
    if (position == .not_module) return;
    if (position == .import_fallback) return;

    const assign = node.as_assign() orelse return;
    const value = assign.value() orelse return;
    var targets = assign.targets();

    for (0..node.node_count()) |_| {
        const target = targets.next() orelse break;

        python_emit_target_against_value(context, sink, table, &.{
            .target = target,
            .value = value,
        });
    }
}

fn python_emit_aug_assign(
    context: *const Context,
    sink: *Sink,
    table: *PythonNameTable,
    node: PythonView,
) void {
    assert(node.kind() == .aug_assign);
    assert(context.front.language == .python);

    const position = python_module_position(context, node, false);
    if (position == .not_module) return;
    if (position == .import_fallback) return;

    const target = peel_parens(node.child_first() orelse return);
    if (target.kind() != .name_node) return;

    const name = target.text(context.source);
    if (name.len == 0) return;
    if (support.names_the_discard(context, name)) return;

    const slot = table.find(&.{ .name = name, .source = context.source }) orelse return;
    if (slot.is_reported()) return;

    slot.mark_reported();

    sink.report_formatted(target.span(), state_message, .{
        scan.utf8_or(&.{ .bytes = name, .fallback = "the call" }),
    });
}

fn python_emit_target_against_value(
    context: *const Context,
    sink: *Sink,
    table: *PythonNameTable,
    options: *const struct {
        target: PythonView,
        value: ?PythonView,
    },
) void {
    assert(options.target.node < options.target.node_count());
    assert(context.front.language == .python);

    var stack: [expression_depth_max]PythonTargetMatch = undefined;
    var count: u32 = 1;

    stack[0] = .{ .starred = false, .target = options.target, .value = options.value };

    for (0..expression_steps_max) |_| {
        if (count == 0) return;

        count -= 1;

        const item = stack[count];
        const target = peel_parens(item.target);

        switch (target.kind()) {
            .name_node => python_emit_leaf_target(context, sink, table, &.{
                .starred = item.starred,
                .target = target,
                .value = item.value,
            }),
            .starred => {
                const inner = target.child_first() orelse continue;
                if (count >= expression_depth_max) continue;

                stack[count] = .{ .starred = true, .target = inner, .value = null };
                count += 1;
            },
            .list, .tuple => python_push_unpack_matches(&stack, &count, target, item.value),
            else => {},
        }
    }
}

fn python_emit_leaf_target(
    context: *const Context,
    sink: *Sink,
    table: *PythonNameTable,
    options: *const struct {
        starred: bool,
        target: PythonView,
        value: ?PythonView,
    },
) void {
    assert(options.target.kind() == .name_node);
    assert(context.front.language == .python);

    const name = options.target.text(context.source);
    if (name.len == 0) return;
    if (support.names_the_discard(context, name)) return;

    const slot = table.find(&.{ .name = name, .source = context.source }) orelse return;
    if (slot.is_reported()) return;

    const flagged = flagged: {
        if (options.starred) break :flagged true;

        if (options.value) |held| {
            const body = context.tokens_in(held.span());

            if (!pytest_marks_list(context, name, body)) {
                if (mutable_expression(context, held)) break :flagged true;
            }
        }

        if (slot.is_global_rebound()) break :flagged true;
        if (slot.binding_count() >= 2) break :flagged true;
        break :flagged slot.is_mutated();
    };

    if (!flagged) return;

    slot.mark_reported();

    sink.report_formatted(options.target.span(), state_message, .{
        scan.utf8_or(&.{ .bytes = name, .fallback = "the call" }),
    });
}

fn python_push_unpack_matches(
    stack: *[expression_depth_max]PythonTargetMatch,
    count: *u32,
    target_sequence: PythonView,
    maybe_value: ?PythonView,
) void {
    assert(target_sequence.kind() == .tuple or target_sequence.kind() == .list);
    assert(count.* <= expression_depth_max);
    if (maybe_value) |value| assert(value.tree == target_sequence.tree);

    var target_items: [python_unpack_items_max]PythonView = undefined;
    var target_count: u32 = 0;
    var star_index: ?u32 = null;
    var children = target_sequence.children();

    for (0..python_unpack_items_max) |_| {
        const child = children.next() orelse break;

        if (child.kind() == .starred) {
            if (star_index == null) star_index = target_count;
        }

        target_items[target_count] = child;
        target_count += 1;
    }

    var value_items: [python_unpack_items_max]PythonView = undefined;

    const value_count = if (maybe_value) |value|
        python_unpack_value_elements(value, &value_items)
    else
        0;

    for (0..target_count) |step| {
        const ordinal: u32 = target_count - 1 - @as(u32, @intCast(step));
        if (count.* >= expression_depth_max) return;

        const matched = python_matched_value_element(
            value_items[0..value_count],
            .{ .ordinal = ordinal, .star_index = star_index, .target_count = target_count },
        );

        stack[count.*] = .{
            .starred = false,
            .target = target_items[ordinal],
            .value = matched,
        };

        count.* += 1;
    }
}

fn python_unpack_value_elements(
    unpacked: PythonView,
    out: *[python_unpack_items_max]PythonView,
) u32 {
    assert(unpacked.node < unpacked.node_count());

    const value = peel_parens(unpacked);

    if (value.kind() != .tuple) {
        if (value.kind() != .list) return 0;
    }

    var count: u32 = 0;
    var children = value.children();

    for (0..python_unpack_items_max) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .starred) return 0;

        out[count] = child;
        count += 1;
    }

    if (children.next() != null) return 0;

    assert(count <= python_unpack_items_max);

    return count;
}

fn python_matched_value_element(
    values: []const PythonView,
    options: struct { ordinal: u32, star_index: ?u32, target_count: u32 },
) ?PythonView {
    assert(options.ordinal < options.target_count);

    if (values.len == 0) return null;

    if (options.star_index) |star| {
        if (values.len + 1 < options.target_count) return null;
        if (options.ordinal < star) return values[options.ordinal];
        if (options.ordinal == star) return null;
        return values[values.len - (options.target_count - options.ordinal)];
    }

    if (values.len != options.target_count) return null;
    return values[options.ordinal];
}

fn python_module_position(
    context: *const Context,
    node: PythonView,
    is_walrus: bool,
) PythonModulePosition {
    assert(node.node < node.node_count());
    assert(context.front.language == .python);

    var current = node;
    var in_branch = false;

    for (0..target_depth_max) |_| {
        const parent = current.parent() orelse break;

        switch (parent.kind()) {
            .async_function_def, .class_def, .function_def => {
                if (current.kind() == .block) return .not_module;
            },
            .lambda => if (current.sibling_next() == null) return .not_module,
            .dict_comp, .generator_exp, .list_comp, .set_comp => {
                if (!is_walrus) return .not_module;
            },
            .except_handler => {
                if (recovers_an_import(context, context.view(parent.index()))) {
                    return .import_fallback;
                }

                in_branch = true;
            },
            .@"if" => {
                const condition = parent.child_first();
                const in_if_test = condition != null and
                    condition.?.index() == current.index() and
                    python_is_if_head(parent);

                if (!in_if_test) in_branch = true;
            },
            .else_clause, .match, .match_case, .@"try", .try_star => in_branch = true,
            .module => break,
            else => {},
        }

        current = parent;
    }

    return if (in_branch) .conditional else .unconditional;
}

fn python_is_if_head(if_node: PythonView) bool {
    assert(if_node.kind() == .@"if");
    assert(if_node.token_start() <= if_node.token_end());

    var positions = if_node.positions();

    for (0..if_node.token_end() - if_node.token_start() + 1) |_| {
        const position = positions.next() orelse return false;
        const kind = if_node.token_kind(position);
        if (kind.is_trivia()) continue;
        if (kind == .newline) continue;
        return kind == .if_keyword;
    }

    return false;
}

fn odin_module_report(context: *const Context, sink: *Sink) void {
    var declarations = context.views(.declaration);

    assert(context.conventions.assignment_declares);
    assert(context.conventions.declarations_spell_constancy);

    for (0..declarations.remaining) |_| {
        const node = declarations.next() orelse break;

        assert(node.category() == .declaration);

        if (!module_level(context, node)) {
            if (!stores_statically(context, node)) continue;
        }

        odin_bindings_report(context, sink, node);
    }

    if (context.front.language == .odin) static_assignments_report(context, sink);
}

fn static_assignments_report(context: *const Context, sink: *Sink) void {
    var assignments = context.views(.assignment);

    assert(context.front.language == .odin);

    for (0..assignments.remaining) |_| {
        const node = assignments.next() orelse break;

        assert(node.category() == .assignment);

        if (!module_level(context, node)) {
            if (!stores_statically(context, node)) continue;
        }

        odin_names_report(context, sink, node);
    }
}

fn stores_statically(context: *const Context, node: View) bool {
    assert(node.category() == .declaration or node.category() == .assignment);

    if (context.front.language != .odin) return false;

    const body = context.tokens_in(node.span());
    const attributes = body[0..attribute_end(context, body)];

    for (static_attributes) |attribute| {
        if (carries_an_attribute(context, attributes, attribute)) return true;
    }

    return false;
}

fn odin_bindings_report(context: *const Context, sink: *Sink, node: View) void {
    assert(node.category() == .declaration);

    const declaration = node.as_declaration() orelse return;
    if (declaration.is_constant()) return;

    odin_names_report(context, sink, node);
}

fn odin_names_report(context: *const Context, sink: *Sink, node: View) void {
    assert(node.category() == .declaration or node.category() == .assignment);

    const body = context.tokens_in(node.span());
    const start = attribute_end(context, body);

    assert(start <= body.len);

    if (carries_an_attribute(context, body[0..start], read_only_attribute)) return;

    const separator = bare_names_end(body, start) orelse return;

    assert(separator > start);

    for (body[start..separator]) |token| {
        if (token.kind != .identifier) continue;

        const name = context.text(token);

        assert(name.len > 0);

        if (support.names_the_discard(context, name)) continue;

        sink.report_formatted(token.span(), state_message, .{
            scan.utf8_or(&.{ .bytes = name, .fallback = "the call" }),
        });
    }
}

fn pytest_marks_list(context: *const Context, name: []const u8, body: []const Token) bool {
    assert(name.len > 0);

    if (!std.mem.eql(u8, name, pytest_marks_name)) return false;
    if (body.len == 0) return false;
    if (!std.mem.eql(u8, context.text(body[0]), "[")) return false;

    var depth: u32 = 0;

    for (body, 0..) |token, offset| {
        assert(token.end() <= context.source.len);

        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth != 1) continue;
        if (!token.is_punctuation(.comma)) continue;

        const rest = trimmed(body[offset + 1 ..]);
        if (rest.len == 0) return false;
        return !rest[0].closes_a_group_or_block();
    }

    return false;
}

fn python_module_token_resolves(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.front.language == .python);

    switch (context.front.bindings()) {
        .python => |semantic| {
            const reference = semantic.reference_bound_named(token.span()) orelse {
                return !context.inside(.@"struct", token.offset);
            };

            const bound = semantic.reference_at(reference).resolution.bound;

            return semantic.at(bound).scope == 0;
        },
        else => return !context.inside(.@"struct", token.offset),
    }
}

fn python_resolves_to_module(
    context: *const Context,
    token: Token,
    function: View,
    name: []const u8,
) bool {
    assert(token.end() <= context.source.len);
    assert(std.mem.findScalar(Category, &Context.callable_categories, function.category()) != null);
    assert(name.len > 0);

    switch (context.front.bindings()) {
        .python => |semantic| {
            const reference = semantic.reference_bound_named(token.span()) orelse {
                return resolves_to_the_module(context, function, name);
            };

            const bound = semantic.reference_at(reference).resolution.bound;

            return semantic.at(bound).scope == 0;
        },
        else => return resolves_to_the_module(context, function, name),
    }
}

fn follows_a_dot(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;
    return context.tokens[index - 1].is_punctuation(.dot);
}

fn mutates_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const trailer = trailer_of(context, index);

    assert(trailer.end > index);

    if (calls_trailer_mutator(context, .{ .end = trailer.end, .start = index })) return true;
    if (passed_to_a_mutating_function(context, .{
        .end = trailer.end,
        .start = trailer.start,
    })) return true;

    if (!trailer.has_member) return false;
    if (deleted_at(context, trailer.start)) return true;
    if (trailer_is_store_or_delete(context, index)) return true;
    if (trailer.end >= context.tokens.len) return false;

    return safety.compounds_an_assignment(context, context.tokens[trailer.end]);
}

fn calls_trailer_mutator(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;

    if (options.end < options.start + 3) return false;
    if (options.end >= tokens.len) return false;
    if (!tokens[options.end].is_punctuation(.paren_open)) return false;
    if (!tokens[options.end - 2].is_punctuation(.dot)) return false;
    if (tokens[options.end - 1].kind != .identifier) return false;

    return calls_a_python_mutator(context, options.end - 1);
}

fn calls_a_python_mutator(context: *const Context, method: u32) bool {
    assert(method < context.tokens.len);
    assert(context.tokens[method].kind == .identifier);

    const tokens = context.tokens;

    if (method + 2 >= tokens.len) return false;
    if (!tokens[method + 1].is_punctuation(.paren_open)) return false;

    const name = context.text(tokens[method]);

    if (!scan.word_in(&python_mutation_methods, name)) return false;
    if (!scan.word_in(&python_argument_methods, name)) return true;

    const close = context.pairs.partner_of(method + 1) orelse return false;

    return has_significant_between(tokens, .{ .end = close, .start = method + 2 });
}

fn has_significant_between(
    tokens: []const Token,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start <= tokens.len);
    assert(options.end <= tokens.len);

    if (options.start >= options.end) return false;

    for (tokens[options.start..options.end]) |token| {
        if (Token.is_significant(token.kind)) return true;
    }

    return false;
}

fn passed_to_a_mutating_function(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;
    const open = context.significant_before(options.start) orelse return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const after = context.significant_after(options.end - 1) orelse return false;

    const ends_argument = ends_argument: {
        if (tokens[after].is_punctuation(.comma)) break :ends_argument true;

        break :ends_argument tokens[after].is_punctuation(.paren_close);
    };

    if (!ends_argument) return false;

    const callee = context.significant_before(open) orelse return false;
    if (tokens[callee].kind != .identifier) return false;

    return python_calls_first_argument_mutator(context, callee);
}

fn python_calls_first_argument_mutator(context: *const Context, callee: u32) bool {
    assert(context.front.language == .python);
    assert(callee < context.tokens.len);

    const tokens = context.tokens;
    var tail: PythonTail = .{};
    var head = callee;

    for (0..python_path_segment_max) |_| {
        const dot = context.significant_before(head) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) break;

        const previous = context.significant_before(dot) orelse {
            return std.mem.eql(u8, context.text(tokens[callee]), shuffle_method);
        };

        if (tokens[previous].kind != .identifier) {
            return std.mem.eql(u8, context.text(tokens[callee]), shuffle_method);
        }

        if (tail.count == python_path_segment_max) return false;

        tail.segments[tail.count] = context.text(tokens[head]);
        tail.count += 1;
        head = previous;
    }

    if (context.significant_before(head)) |before| {
        if (tokens[before].is_punctuation(.dot)) {
            return std.mem.eql(u8, context.text(tokens[callee]), shuffle_method);
        }
    }

    var builder: PathBuilder = .{};

    if (python_resolve_path(context, tokens[head], &tail, &builder)) |resolved| {
        if (scan.word_in(&python_mutator_call_paths, resolved.path)) return true;
        if (resolved.imported) return false;
        if (scan.word_in(&python_mutator_bare_paths, resolved.path)) return true;
    }

    if (head == callee) return false;
    return std.mem.eql(u8, context.text(tokens[callee]), shuffle_method);
}

fn trailer_is_store_or_delete(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.front.language == .python);

    const view = context.view_at(.name, context.tokens[index].offset) orelse return false;
    var current = view.python;

    for (0..target_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .attribute, .subscript => {
                const first = parent.child_first() orelse return false;
                if (first.index() != current.index()) return false;

                current = parent;
            },
            .parenthesized => current = parent,
            else => return is_store_or_delete_target(current),
        }
    }

    return false;
}

fn is_store_or_delete_target(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..target_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .list, .parenthesized, .starred, .tuple => current = parent,
            .assign => return current.sibling_next() != null,
            .aug_assign, .async_for, .comprehension, .@"for" => {
                const first = parent.child_first() orelse return false;
                return first.index() == current.index();
            },
            .ann_assign => {
                const first = parent.child_first() orelse return false;
                if (first.index() != current.index()) return false;

                const assign = parent.as_assign() orelse return false;
                return assign.value() != null;
            },
            .delete => return true,
            .with_item => {
                const first = parent.child_first() orelse return false;
                return first.index() != current.index();
            },
            else => return false,
        }
    }

    return false;
}

fn trailer_of(context: *const Context, index: u32) Trailer {
    assert(index < context.tokens.len);
    assert(context.front.language == .python);

    const tokens = context.tokens;
    var trailer: Trailer = .{ .end = index + 1, .has_member = false, .start = index };

    for (0..tokens.len) |_| {
        if (trailer.end >= tokens.len) break;

        const token = tokens[trailer.end];

        if (token.is_punctuation(.bracket_open)) {
            const close = context.pairs.partner_of(trailer.end) orelse break;

            assert(close > trailer.end);

            trailer.end = close + 1;
            trailer.has_member = true;

            continue;
        }

        if (token.is_punctuation(.paren_close)) {
            if (!closes_a_group(context, &trailer)) break;

            trailer.end += 1;
            trailer.start -= 1;

            continue;
        }

        if (!token.is_punctuation(.dot)) break;
        if (trailer.end + 1 >= tokens.len) break;
        if (tokens[trailer.end + 1].kind != .identifier) break;

        trailer.end += 2;
        trailer.has_member = true;
    }

    assert(trailer.start <= index);
    assert(trailer.end > index);

    return trailer;
}

fn closes_a_group(context: *const Context, trailer: *const Trailer) bool {
    assert(trailer.start < trailer.end);
    assert(trailer.end < context.tokens.len);

    if (trailer.start == 0) return false;

    const open = trailer.start - 1;
    const partner = context.pairs.partner_of(open) orelse return false;
    if (partner != trailer.end) return false;

    return !follows_a_callee(context, open);
}

fn follows_a_callee(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    if (open == 0) return false;

    const before = context.tokens[open - 1];

    return switch (before.kind) {
        .identifier, .string => true,
        .punctuation => |held| switch (held) {
            .bracket_close, .paren_close => true,
            else => false,
        },
        .block_end, .block_start, .comment, .keyword, .newline, .number => false,
    };
}

fn deleted_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const before = context.tokens[index - 1];
    if (before.kind != .keyword) return false;
    return std.mem.eql(u8, context.text(before), delete_word);
}

fn resolves_to_the_module(context: *const Context, function: View, name: []const u8) bool {
    assert(std.mem.findScalar(Category, &Context.callable_categories, function.category()) != null);
    assert(name.len > 0);

    var current: ?View = function;

    for (0..context.front.node_count()) |_| {
        const held = current orelse return true;
        const scope = scope_of(context, held, name);

        if (scope.global) return true;
        if (scope.nonlocal) return false;
        if (scope.bound) return false;

        current = held.enclosing_function();
    }

    return true;
}

fn scope_of(context: *const Context, function: View, name: []const u8) Scope {
    assert(std.mem.findScalar(Category, &Context.callable_categories, function.category()) != null);
    assert(name.len > 0);

    const span = function.span();
    const start = safety.span_start(context, span);
    const end = safety.span_end(context, span);

    assert(start <= end);

    var scope: Scope = .{};

    for (context.tokens[start..end], start..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (follows_a_dot(context, index)) continue;

        const owner = binding_owner(context, index) orelse continue;
        if (owner.index() != function.index()) continue;

        if (declaring_word(context, index)) |word| {
            if (std.mem.eql(u8, word, global_word)) {
                scope.global = true;
            } else {
                scope.nonlocal = true;
            }

            continue;
        }

        if (binds_at(context, index)) scope.bound = true;
    }

    return scope;
}

fn binding_owner(context: *const Context, index: u32) ?View {
    assert(index < context.tokens.len);

    const innermost = context.function_at(context.tokens[index].offset) orelse return null;
    if (index == 0) return innermost;

    const before = context.tokens[index - 1];
    if (!before.is_keyword(.function)) return innermost;
    if (innermost.span().offset > before.offset) return innermost;
    return innermost.enclosing_function();
}

fn declaring_word(context: *const Context, index: u32) ?[]const u8 {
    assert(index < context.tokens.len);

    var offset = index;

    for (0..index) |_| {
        offset -= 1;

        const token = context.tokens[offset];

        if (token.is_keyword(.global)) return context.text(token);
        if (token.kind == .identifier) continue;
        if (!token.is_punctuation(.comma)) return null;
    }

    return null;
}

fn binds_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const after: ?Token = if (index + 1 < tokens.len) tokens[index + 1] else null;
    const trailed = if (after) |held| trails_a_name(held) else false;

    if (after) |held| {
        if (std.mem.eql(u8, context.text(held), alias_word)) return false;
        if (std.mem.eql(u8, context.text(held), walrus_operator)) return true;
    }

    if (index > 0) {
        const before = tokens[index - 1];

        if (before.kind == .keyword) {
            const word = context.text(before);

            if (std.mem.eql(u8, word, import_word)) return true;
            if (scan.word_in(&binding_words, word)) return !trailed;
        }
    }

    if (trailed) return false;
    if (parameter_at(context, index)) return true;
    return targets_at(context, index);
}

fn trails_a_name(token: Token) bool {
    if (token.is_punctuation(.dot)) return true;
    return token.is_punctuation(.bracket_open);
}

fn parameter_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (index == 0) return false;
    if (index + 1 >= tokens.len) return false;

    const before = tokens[index - 1];
    const after = tokens[index + 1];
    const lambda = before.is_keyword(.lambda);

    const opens = lambda or before.is_punctuation(.paren_open) or
        before.is_punctuation(.comma) or before.is_punctuation(.star);

    const closes = after.is_punctuation(.comma) or after.is_punctuation(.paren_close) or
        after.is_punctuation(.colon) or after.is_punctuation(.assign);

    if (!opens) return false;
    if (!closes) return false;
    if (lambda) return true;
    return context.inside(.parameters, tokens[index].offset);
}

fn targets_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const first = target_list_start(context, index);

    assert(first <= index);

    if (!safety.follows_a_statement_break(context, first)) {
        assert(first > 0);

        return opens_a_target_list(context, first - 1);
    }

    const operator = target_list_end(context, index);
    if (operator >= context.tokens.len) return false;

    const token = context.tokens[operator];
    if (token.is_punctuation(.assign)) return true;
    if (safety.compounds_an_assignment(context, token)) return true;
    if (!token.is_punctuation(.colon)) return false;
    return first == index and operator == index + 1;
}

fn target_list_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    var first = index;

    for (0..index) |_| {
        if (!lists_a_target(context.tokens[first - 1])) break;

        first -= 1;

        if (first == 0) break;
    }

    assert(first <= index);

    return first;
}

fn target_list_end(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    const end: u32 = for (context.tokens[index + 1 ..], index + 1..) |token, offset| {
        if (!lists_a_target(token)) break @intCast(offset);
    } else @intCast(context.tokens.len);

    assert(end > index);
    assert(end <= context.tokens.len);

    return end;
}

fn lists_a_target(token: Token) bool {
    if (token.kind == .identifier) return true;
    if (token.is_punctuation(.comma)) return true;
    return token.is_punctuation(.star);
}

fn opens_a_target_list(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    if (token.is_keyword(.import)) return std.mem.eql(u8, text, import_word);
    if (!token.is_keyword(.loop)) return false;
    if (!std.mem.eql(u8, text, for_word)) return false;
    if (safety.follows_a_statement_break(context, index)) return true;
    if (index == 0) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[index - 1]), async_word)) return false;
    return safety.follows_a_statement_break(context, index - 1);
}

fn module_level(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    var ancestors = node.ancestors();

    assert(node.category() == .declaration or node.category() == .assignment);

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return true;

        assert(parent.index() != node.index());

        switch (parent.category()) {
            .function, .lambda, .@"struct" => return false,
            .except => if (recovers_an_import(context, parent)) return false,
            else => {},
        }
    }

    return true;
}

fn recovers_an_import(context: *const Context, handler: View) bool {
    assert(handler.category() == .except);
    assert(handler.span().end() <= context.source.len);

    const keyword = context.lexer_index_at(handler.span().offset) orelse return false;
    if (!context.tokens[keyword].is_keyword(.except)) return false;

    const clause = except_clause_of(context, keyword);

    for (clause.start..clause.end) |position| {
        if (names_import_error(context, clause, @intCast(position))) return true;
    }

    return false;
}

fn except_clause_of(context: *const Context, keyword: u32) Clause {
    assert(keyword < context.tokens.len);
    assert(context.tokens[keyword].is_keyword(.except));

    const tokens = context.tokens;
    const starred = keyword + 1 < tokens.len and tokens[keyword + 1].is_punctuation(.star);
    const start = if (starred) keyword + 2 else keyword + 1;
    const empty: Clause = .{ .end = start, .start = start };

    if (start >= tokens.len) return empty;

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, position| {
        const offset: u32 = @intCast(position);

        if (token.opens_a_group()) depth += 1;
        if (token.closes_a_group()) depth -|= 1;
        if (depth > 0) continue;

        if (token.is_punctuation(.colon)) {
            if (token.length == 1) return .{ .end = offset, .start = start };
        }

        if (token.is_keyword(.other)) {
            if (std.mem.eql(u8, context.text(token), alias_word)) {
                return .{ .end = offset, .start = start };
            }
        }

        if (ends_an_except_header(token)) return empty;
    }

    return empty;
}

fn ends_an_except_header(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const ends = switch (token.kind) {
        .block_end, .block_start, .newline => true,
        .punctuation => |punctuation| punctuation == .semicolon,
        .comment, .identifier, .keyword, .number, .string => false,
    };

    if (ends) assert(token.kind != .identifier);

    return ends;
}

fn names_import_error(context: *const Context, clause: Clause, offset: u32) bool {
    assert(clause.start <= offset);
    assert(offset < clause.end);

    const token = context.tokens[offset];

    if (token.kind != .identifier) return false;
    if (!scan.word_in(&import_errors, context.text(token))) return false;
    if (inside_a_clause_call(context, clause, offset)) return false;

    if (offset + 1 < clause.end) {
        const next = context.tokens[offset + 1];
        if (next.is_punctuation(.dot)) return false;
        if (next.opens_a_group()) return false;
    }

    if (offset == clause.start) return true;
    if (!context.tokens[offset - 1].is_punctuation(.dot)) return true;

    return clause_qualified_by_builtins(context, clause, offset - 1);
}

fn clause_qualified_by_builtins(context: *const Context, clause: Clause, dot: u32) bool {
    assert(clause.start <= dot);
    assert(context.tokens[dot].is_punctuation(.dot));

    if (dot == clause.start) return false;

    const module = context.tokens[dot - 1];

    if (module.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(module), builtins_module)) return false;
    if (dot - 1 == clause.start) return true;

    return !context.tokens[dot - 2].is_punctuation(.dot);
}

fn inside_a_clause_call(context: *const Context, clause: Clause, offset: u32) bool {
    assert(clause.start <= offset);
    assert(offset < clause.end);

    var depth: u32 = 0;

    for (0..offset - clause.start) |step| {
        const cursor = offset - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group()) depth += 1;
        if (!token.opens_a_group()) continue;

        if (depth > 0) {
            depth -= 1;

            continue;
        }

        if (cursor == clause.start) return false;

        const before = context.tokens[cursor - 1];
        if (before.kind == .identifier) return true;
        if (before.closes_a_group()) return true;
    }

    return false;
}

fn bare_names_end(body: []const Token, start: u32) ?u32 {
    assert(start <= body.len);

    var expects_a_name = true;

    const separator: u32 = for (body[start..], start..) |token, offset| {
        if (!Token.is_significant(token.kind)) continue;

        if (expects_a_name) {
            if (token.kind != .identifier) return null;

            expects_a_name = false;

            continue;
        }

        if (separates_a_binding(token)) break @intCast(offset);
        if (!token.is_punctuation(.comma)) return null;

        expects_a_name = true;
    } else return null;

    assert(separator > start);
    assert(separator < body.len);

    return separator;
}

fn separates_a_binding(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const punctuation = switch (token.kind) {
        .punctuation => |held| held,
        else => return false,
    };

    assert(token.kind == .punctuation);

    const separates = switch (punctuation) {
        .assign, .assign_declare, .colon => true,
        else => false,
    };

    if (separates) assert(!token.opens_a_group_or_block());

    return separates;
}

fn attribute_end(context: *const Context, body: []const Token) u32 {
    assert(body.len <= context.tokens.len);

    var end: u32 = 0;

    for (0..body.len) |_| {
        const start = significant_from(body, end);
        const next = attribute_group_end(context, body, start) orelse break;

        assert(next > end);
        assert(next <= body.len);

        end = next;
    }

    return if (end == 0) 0 else significant_from(body, end);
}

fn attribute_group_end(context: *const Context, body: []const Token, start: u32) ?u32 {
    assert(start <= body.len);

    if (start + 1 >= body.len) return null;
    if (!std.mem.eql(u8, context.text(body[start]), "@")) return null;

    const opener = body[start + 1];

    const end = if (opener.kind == .identifier)
        start + 2
    else if (opener.is_punctuation(.paren_open))
        group_end(body, start + 1)
    else
        return null;

    assert(end > start + 1);
    assert(end <= body.len);

    return end;
}

fn group_end(body: []const Token, open: u32) u32 {
    assert(open < body.len);
    assert(body[open].is_punctuation(.paren_open));

    var depth: u32 = 0;

    const end: u32 = for (body[open..], open..) |token, offset| {
        if (token.is_punctuation(.paren_open)) depth += 1;
        if (!token.is_punctuation(.paren_close)) continue;

        depth -= 1;

        if (depth == 0) break @intCast(offset + 1);
    } else @intCast(body.len);

    assert(end > open);
    assert(end <= body.len);

    return end;
}

fn significant_from(body: []const Token, start: u32) u32 {
    assert(start <= body.len);

    const position = for (body[start..], start..) |token, offset| {
        if (Token.is_significant(token.kind)) break offset;
    } else body.len;

    assert(position >= start);

    return @intCast(position);
}

fn carries_an_attribute(context: *const Context, attributes: []const Token, word: []const u8) bool {
    assert(attributes.len <= context.tokens.len);
    assert(word.len > 0);

    for (attributes, 0..) |token, offset| {
        if (offset == 0) continue;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), word)) continue;

        const before = attributes[offset - 1];
        if (before.is_punctuation(.paren_open)) return true;
        if (before.is_punctuation(.comma)) return true;
        if (std.mem.eql(u8, context.text(before), "@")) return true;
    }

    return false;
}

fn trimmed(body: []const Token) []const Token {
    assert(body.len <= std.math.maxInt(u32));

    var start: usize = 0;
    var end: usize = body.len;

    for (body) |token| {
        if (Token.is_significant(token.kind)) break;

        start += 1;
    }

    for (0..body.len) |_| {
        if (end <= start) break;
        if (Token.is_significant(body[end - 1].kind)) break;

        end -= 1;
    }

    assert(start <= end);
    assert(end <= body.len);

    return body[start..end];
}

fn mutable_expression(context: *const Context, root: PythonView) bool {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());

    var pending: [expression_depth_max]PythonView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..expression_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = peel_parens(pending[count]);

        switch (current.kind()) {
            .dict,
            .dict_comp,
            .generator_exp,
            .list,
            .list_comp,
            .set,
            .set_comp,
            .starred,
            => return true,
            .call => {
                if (mutable_call(context, current)) return true;
            },
            .subscript => {
                if (current.child_first_of(.slice) == null) continue;

                const base = current.child_first() orelse continue;
                const resolved = python_slice_base(context, base) orelse continue;

                push_node(&pending, &count, resolved);
            },
            .bin_op => {
                if (is_mutable_bin_op(current)) push_children(&pending, &count, current);
            },
            .bool_op => push_children(&pending, &count, current),
            .if_exp => {
                if (current.child_at(0)) |branch_then| push_node(&pending, &count, branch_then);
                if (current.child_at(2)) |branch_else| push_node(&pending, &count, branch_else);
            },
            else => {},
        }
    }

    return false;
}

fn python_slice_base(context: *const Context, root: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());

    var current = peel_parens(root);

    for (0..alias_chain_max) |_| {
        if (current.kind() == .named_expr) {
            current = peel_parens(current.child_at(1) orelse return null);

            continue;
        }

        if (current.kind() != .name_node) return current;

        const position = current.token_first(.identifier) orelse return null;
        const bound = binding_of_token(context, current.token_at(position)) orelse return null;

        switch (bound.class) {
            .constant, .local => {},
            else => return null,
        }

        const next = python_binding_value(context, bound) orelse return null;
        const peeled = peel_parens(next);
        if (peeled.index() == current.index()) return null;

        current = peeled;
    }

    return if (current.kind() == .name_node) null else current;
}

fn python_binding_value(context: *const Context, bound: Binding) ?PythonView {
    assert(context.front.language == .python);
    assert(bound.name.end() <= context.source.len);

    if (bound.node >= context.front.node_count()) return null;

    const held = context.view(bound.node).python;

    if (held.kind() == .name_node) {
        if (python_starred_target_of(held)) |starred| return starred;
        if (no_recursion_python.binding_assigned_value(held)) |value| return value;
    }

    if (binding_value_of(context, bound)) |value| {
        if (python_is_unpacked(held)) return null;
        if (value == .python) return value.python;
    }

    const named = if (held.kind() == .named_expr) held else held.parent() orelse return null;
    if (named.kind() != .named_expr) return null;

    return named.child_at(1);
}

fn python_starred_target_of(name: PythonView) ?PythonView {
    assert(name.kind() == .name_node);
    assert(name.node < name.node_count());

    var current = name;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .parenthesized => current = parent,
            .starred => return if (python_is_unpacked(parent)) parent else null,
            else => return null,
        }
    }

    return null;
}

fn python_is_unpacked(node: PythonView) bool {
    assert(node.node < node.node_count());
    assert(node.kind().is_node());

    var current = node;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .list, .tuple => return true,
            .parenthesized => current = parent,
            else => return false,
        }
    }

    return false;
}

fn push_node(pending: *[expression_depth_max]PythonView, count: *u32, node: PythonView) void {
    assert(count.* <= expression_depth_max);
    assert(node.node < node.node_count());

    if (count.* == expression_depth_max) return;

    pending[count.*] = node;
    count.* += 1;
}

fn push_children(pending: *[expression_depth_max]PythonView, count: *u32, node: PythonView) void {
    assert(count.* <= expression_depth_max);
    assert(node.node < node.node_count());

    var children = node.children();

    for (0..node.node_count()) |_| {
        const child = children.next() orelse break;
        if (count.* == expression_depth_max) break;

        pending[count.*] = child;
        count.* += 1;
    }
}

fn is_mutable_bin_op(node: PythonView) bool {
    assert(node.kind() == .bin_op);
    assert(node.node < node.node_count());

    const operation = node.as_operation() orelse return false;
    var operators = operation.operator_tokens();

    for (0..node.token_end() - node.token_start() + 1) |_| {
        const position = operators.next() orelse return false;
        const kind = node.token_kind(position);

        if (kind.is_trivia()) continue;
        if (kind == .newline) continue;

        return switch (kind) {
            .ampersand, .bar, .caret, .minus, .plus, .star => true,
            else => false,
        };
    }

    return false;
}

fn mutable_call(context: *const Context, call_node: PythonView) bool {
    assert(context.front.language == .python);
    assert(call_node.kind() == .call);

    const call = call_node.as_call() orelse return false;
    const callee = peel_parens(call.callee() orelse return false);
    var tail: PythonTail = .{};
    const head = python_view_split(context, callee, &tail) orelse return false;
    var builder: PathBuilder = .{};
    const resolved = python_resolve_path(context, head, &tail, &builder) orelse return false;

    if (scan.word_in(&python_mutable_call_paths, resolved.path)) return true;
    if (resolved.imported) return false;
    return scan.word_in(&python_mutable_bare_paths, resolved.path);
}

fn python_view_split(context: *const Context, root: PythonView, tail: *PythonTail) ?Token {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());
    assert(tail.count <= python_path_segment_max);

    var current = peel_parens(root);

    for (0..python_path_segment_max + 1) |_| {
        switch (current.kind()) {
            .name_node => {
                const position = current.token_first(.identifier) orelse return null;
                return current.token_at(position);
            },
            .attribute => {
                if (tail.count == python_path_segment_max) return null;

                const position = current.token_first(.identifier) orelse return null;

                tail.segments[tail.count] = context.text(current.token_at(position));
                tail.count += 1;
                current = peel_parens(current.child_first() orelse return null);
            },
            else => return null,
        }
    }

    return null;
}

fn python_resolve_path(
    context: *const Context,
    initial: Token,
    tail: *PythonTail,
    builder: *PathBuilder,
) ?ResolvedPath {
    assert(context.front.language == .python);
    assert(initial.end() <= context.source.len);
    assert(tail.count <= python_path_segment_max);

    var head = initial;

    for (0..alias_chain_max) |_| {
        const bound = binding_of_token(context, head) orelse {
            builder.append_segment(context.text(head));
            tail.append_to(builder);

            const path = builder.slice() orelse return null;
            return .{ .imported = false, .path = path };
        };

        switch (bound.class) {
            .import => {
                if (!python_append_import_prefix(context, builder, bound)) return null;

                tail.append_to(builder);

                const path = builder.slice() orelse return null;
                return .{ .imported = true, .path = path };
            },
            .local, .constant => {
                const value = binding_value_of(context, bound) orelse return null;
                if (value != .python) return null;

                const next = python_view_split(context, value.python, tail) orelse return null;
                if (next.offset == head.offset) return null;

                head = next;
            },
            else => return null,
        }
    }

    return null;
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

fn peel_parens(root: PythonView) PythonView {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..paren_peel_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    return current;
}

fn python_class_attributes_report(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var classes = context.views(.@"struct");

    for (0..classes.remaining) |_| {
        const class_view = classes.next() orelse break;
        const class_def = class_view.python.as_class() orelse continue;
        const name_position = class_def.name_token() orelse continue;
        const class_name = context.text(class_view.python.token_at(name_position));
        const body = class_def.body() orelse continue;

        class_body_attributes_report(context, sink, class_view, class_name, body);
    }
}

fn class_body_attributes_report(
    context: *const Context,
    sink: *Sink,
    class_view: View,
    class_name: []const u8,
    body: PythonView,
) void {
    assert(class_view.category() == .@"struct");
    assert(class_name.len > 0);
    assert(body.kind() == .block);

    var reported: ReportedNames = .{};
    var stack: [expression_depth_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = body;

    for (0..body.node_count() + 1) |_| {
        if (count == 0) return;

        count -= 1;

        const current = stack[count];

        switch (current.kind()) {
            .async_function_def, .class_def, .function_def, .lambda => continue,
            .assign, .ann_assign => {
                class_statement_report(context, sink, &reported, class_view, class_name, current);
            },
            .except_handler => {
                const except_view = context.view(current.index());
                if (recovers_an_import(context, except_view)) continue;

                push_class_children(&stack, &count, current);
            },
            .async_with,
            .block,
            .else_clause,
            .finally_clause,
            .@"if",
            .match,
            .match_case,
            .@"try",
            .try_star,
            .with,
            => push_class_children(&stack, &count, current),
            else => {},
        }
    }
}

fn push_class_children(
    stack: *[expression_depth_max]PythonView,
    count: *u32,
    node: PythonView,
) void {
    assert(count.* <= expression_depth_max);
    assert(node.node < node.node_count());

    const start = count.*;
    var children = node.children();

    for (0..node.node_count()) |_| {
        const child = children.next() orelse break;
        if (count.* == expression_depth_max) break;

        stack[count.*] = child;
        count.* += 1;
    }

    std.mem.reverse(PythonView, stack[start..count.*]);
}

fn class_statement_report(
    context: *const Context,
    sink: *Sink,
    reported: *ReportedNames,
    class_view: View,
    class_name: []const u8,
    statement: PythonView,
) void {
    assert(class_view.category() == .@"struct");
    assert(statement.kind() == .assign or statement.kind() == .ann_assign);
    assert(class_name.len > 0);

    const assign = statement.as_assign() orelse return;
    const value = assign.value() orelse return;
    const class: PythonClass = .{ .name = class_name, .view = class_view };
    var targets = assign.targets();

    for (0..statement.node_count()) |_| {
        const target = targets.next() orelse break;

        class_target_report(context, sink, reported, &class, .{
            .starred = false,
            .target = target,
            .value = value,
        });
    }
}

fn class_target_report(
    context: *const Context,
    sink: *Sink,
    reported: *ReportedNames,
    class: *const PythonClass,
    root: PythonTargetMatch,
) void {
    assert(class.view.category() == .@"struct");
    assert(root.target.node < root.target.node_count());

    var stack: [expression_depth_max]PythonTargetMatch = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..expression_steps_max) |_| {
        if (count == 0) return;

        count -= 1;

        const item = stack[count];
        const target = peel_parens(item.target);

        switch (target.kind()) {
            .list, .tuple => python_push_unpack_matches(&stack, &count, target, item.value),
            .name_node => {
                const is_mutable = is_mutable: {
                    if (item.starred) break :is_mutable true;

                    const held = item.value orelse break :is_mutable false;
                    break :is_mutable mutable_expression(context, held);
                };

                if (is_mutable) class_name_report(context, sink, reported, class, target);
            },
            .starred => {
                const inner = target.child_first() orelse continue;

                stack[count] = .{ .starred = true, .target = inner, .value = null };
                count += 1;
            },
            else => {},
        }
    }
}

fn class_name_report(
    context: *const Context,
    sink: *Sink,
    reported: *ReportedNames,
    class: *const PythonClass,
    target: PythonView,
) void {
    assert(class.name.len > 0);
    assert(target.kind() == .name_node);

    const name = target.text(context.source);
    if (name.len == 0) return;
    if (support.names_the_discard(context, name)) return;
    if (reported.contains(name)) return;

    if (!class_attribute_is_mutated(context, class, name)) return;

    reported.record(name);

    sink.report_formatted(target.span(), class_state_message, .{
        scan.utf8_or(&.{ .bytes = name, .fallback = "the call" }),
    });
}

fn class_attribute_is_mutated(
    context: *const Context,
    class: *const PythonClass,
    attribute: []const u8,
) bool {
    assert(attribute.len > 0);
    assert(class.name.len > 0);
    assert(class.view.category() == .@"struct");

    var inside = context.identifiers(attribute, class.view.span());

    for (0..inside.rows.len) |_| {
        const index = inside.next() orelse break;
        if (mutates_class_attribute_at(context, class, index)) return true;
    }

    var everywhere = context.identifiers_named(attribute);
    var receivers = context.receivers_named(class.name);

    if (receivers.positions.remaining() < everywhere.rows.len) {
        for (0..receivers.positions.remaining()) |_| {
            const receiver = receivers.next() orelse break;
            const index = NameLists.member_after(context, receiver) orelse continue;
            if (!std.mem.eql(u8, context.text(context.tokens[index]), attribute)) continue;
            if (mutates_class_attribute_at(context, class, index)) return true;
        }
    } else {
        for (0..everywhere.rows.len) |_| {
            const index = everywhere.next() orelse break;
            if (mutates_class_attribute_at(context, class, index)) return true;
        }
    }

    return false;
}

fn mutates_class_attribute_at(
    context: *const Context,
    class: *const PythonClass,
    attribute: u32,
) bool {
    const tokens = context.tokens;

    assert(attribute < tokens.len);
    assert(class.view.category() == .@"struct");

    if (attribute < 2) return false;
    if (tokens[attribute].kind != .identifier) return false;
    if (!tokens[attribute - 1].is_punctuation(.dot)) return false;

    const receiver = receiver_before(context, attribute) orelse return false;
    const token = tokens[receiver];
    const name = context.text(token);
    const is_self = std.mem.eql(u8, name, self_receiver);
    const is_own = is_self or std.mem.eql(u8, name, class_name_receiver);

    if (is_own) {
        if (!in_method_of_class(context, token.offset, class.view)) return false;
    } else {
        if (!std.mem.eql(u8, name, class.name)) return false;
        if (context.function_at(token.offset) == null) return false;
        if (!receiver_targets_class(context, token, class.view.index())) return false;
    }

    const site: AttributeSite = .{ .attribute = attribute, .receiver = receiver };
    if (mutates_attribute_in_place(context, site)) return true;
    if (is_self) return false;
    return trailer_is_store_or_delete(context, receiver);
}

fn in_method_of_class(context: *const Context, offset: u32, class_view: View) bool {
    assert(offset <= context.source.len);
    assert(class_view.category() == .@"struct");

    if (!class_view.span().contains(offset)) return false;

    const function = context.function_at(offset) orelse return false;
    var ancestors = function.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return false;
        if (parent.category() == .@"struct") return parent.index() == class_view.index();
    }

    return false;
}

fn receiver_targets_class(context: *const Context, receiver: Token, class_node: u32) bool {
    assert(receiver.end() <= context.source.len);
    assert(class_node < context.front.node_count());

    switch (context.front.bindings()) {
        .python => |semantic| {
            const reference = semantic.reference_bound_named(receiver.span()) orelse return true;
            const bound = semantic.reference_at(reference).resolution.bound;
            return semantic.at(bound).node == class_node;
        },
        else => return true,
    }
}

fn mutates_attribute_in_place(context: *const Context, site: AttributeSite) bool {
    assert(site.receiver < site.attribute);
    assert(site.attribute < context.tokens.len);

    const trailer = trailer_of(context, site.receiver);
    if (trailer.end <= site.attribute) return false;

    if (calls_trailer_mutator(context, .{ .end = trailer.end, .start = site.attribute })) {
        return true;
    }

    if (passed_to_a_mutating_function(context, .{
        .end = trailer.end,
        .start = trailer.start,
    })) return true;

    if (trailer.end < context.tokens.len) {
        if (safety.compounds_an_assignment(context, context.tokens[trailer.end])) return true;
    }

    if (!has_member_after(context, .{ .end = trailer.end, .start = site.attribute })) return false;
    if (deleted_at(context, trailer.start)) return true;

    return trailer_is_store_or_delete(context, site.receiver);
}

fn has_member_after(
    context: *const Context,
    range: struct { end: u32, start: u32 },
) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (context.tokens[range.start + 1 .. range.end]) |token| {
        if (!token.is_punctuation(.paren_close)) return true;
    }

    return false;
}

fn receiver_before(context: *const Context, attribute: u32) ?u32 {
    assert(attribute >= 2);
    assert(context.tokens[attribute - 1].is_punctuation(.dot));

    const tokens = context.tokens;
    var close = attribute - 2;
    var depth: u32 = 0;

    for (0..paren_peel_max) |_| {
        if (tokens[close].kind == .identifier) break;
        if (!tokens[close].is_punctuation(.paren_close)) return null;
        if (close == 0) return null;

        close -= 1;
        depth += 1;
    } else return null;

    if (depth > close) return null;

    const start = close - depth;

    for (tokens[start..close]) |token| {
        if (!token.is_punctuation(.paren_open)) return null;
    }

    if (depth > 0) {
        if (follows_a_callee(context, start)) return null;
    }

    if (start > 0) {
        if (tokens[start - 1].is_punctuation(.dot)) return null;
    }

    assert(close < attribute);

    return close;
}

fn segment_last(name: []const u8) []const u8 {
    assert(name.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, name, '.') orelse return name;

    assert(dot < name.len);

    const last = name[dot + 1 ..];

    assert(std.mem.findScalar(u8, last, '.') == null);

    return last;
}

fn top_level(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const innermost = innermost_strictly_within(context, index) orelse return true;
    if (declares_a_member(context, innermost)) return true;
    if (frames_a_body(context, innermost)) return false;

    var ancestors = innermost.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return true;

        assert(held.index() < innermost.index());

        if (declares_a_member(context, held)) return true;
        if (frames_a_body(context, held)) return false;
    }

    return false;
}

fn declares_a_member(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    if (!context.conventions.types_are_values) return false;
    return holds_members(view);
}

fn frames_a_body(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const category = view.category();
    const framed = std.mem.findScalar(Category, &Frame.categories, category) != null;
    if (!framed) return false;
    if (holds_members(view)) return false;
    return Frame.of(context, view) != null;
}

fn holds_members(view: View) bool {
    assert(view.index() < view.node_count());

    const category = view.category();
    if (category == .@"struct") return true;
    if (category != .block) return false;

    assert(category == .block);

    const parent = view.parent() orelse return false;

    assert(parent.index() != view.index());

    return parent.category() == .@"struct";
}

fn innermost_strictly_within(context: *const Context, token: u32) ?View {
    assert(token < context.tokens.len);

    var frames = Frame.covering(context, token);
    var found: ?View = null;

    for (0..context.front.node_count() + 1) |_| {
        const covering = frames.next() orelse break;
        const view = covering.view;

        if (token == covering.frame.start) continue;
        if (view.parent() == null) continue;

        if (found) |held| {
            const offset = view.span().offset;
            const offset_held = held.span().offset;
            if (offset < offset_held) continue;

            if (offset == offset_held) {
                if (view.category() == held.category()) continue;
            }
        }

        found = view;
    }

    if (found) |view| assert(view.parent() != null);

    return found;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(language.lexes());
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a screaming go global is reported" {
    try expect_count(.go, "package main\n\nvar DEBUG bool\n", 1);
}

test "an underscored go global is reported" {
    try expect_count(.go, "package main\n\nvar _cache bool\n", 1);
}

test "a blank go global is a discard" {
    try testing.expect_quiet(@This(), .go, "package main\n\nvar _ Runner = (*Server)(nil)\n");
}

test "a module level let is reported" {
    try expect_count(.javascript, "let count = 0;\n", 1);
}

test "a constant bound to an object is reported" {
    const source = "const a = [];\nconst b = {};\nconst c = new Map();\nconst d = new " ++
        "Set([1]);\nconst e = Array.from(items);\n";

    try expect_count(.typescript, source, 5);
}

test "a constant bound to an allocation with type arguments is reported" {
    const source = "const a = new Map<string, number>();\nconst b = new Set<Map<string, " ++
        "number[]>>();\nconst c = new WeakMap<object, () => void>();\n";

    try expect_count(.typescript, source, 3);
}

test "a frozen allocation with type arguments is quiet" {
    const source = "const a = Object.freeze(new Map<string, number>());\nconst b = " ++
        "Map < limit;\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a frozen constant is quiet" {
    const source = "const a = Object.freeze([]);\nconst b = Object.freeze({ a: 1 });\nconst " ++
        "c = 1;\nconst d = run();\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "an odin inferred declaration is reported" {
    const source = "package main\n\ncount := 0\n@(private) held: int = 0\nnames := " ++
        "map[string]int{}\nCOUNT :: 0\n";

    try expect_count(.odin, source, 3);
}

test "a python comprehension is a mutable literal" {
    try expect_count(.python, "SQUARES = [x * x for x in range(3)]\n", 1);
}

test "a python mutable literal reports whatever its name" {
    try expect_count(.python, "REGISTRY = []\n_cache = {}\nheld: Final = []\n", 3);
}

test "a pytestmark list of two or more marks is quiet" {
    const source = "pytestmark = [pytest.mark.django_db, pytest.mark.fuzz]\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a pytestmark list wrapped over several lines is quiet" {
    const source = "pytestmark = [\n    pytest.mark.django_db,\n    pytest.mark.fuzz,\n]\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "an annotated pytestmark list is quiet" {
    const source = "pytestmark: list[Mark] = [pytest.mark.demo, pytest.mark.e2e]\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a pytestmark list with a parameterized mark is quiet" {
    const source = "pytestmark = [pytest.mark.skipif(a, reason=b), pytest.mark.fuzz]\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a pytestmark list of one mark is reported" {
    try expect_count(.python, "pytestmark = [pytest.mark.fuzz]\n", 1);
    try expect_count(.python, "pytestmark = [pytest.mark.fuzz,]\n", 1);
    try expect_count(.python, "pytestmark = [\n    pytest.mark.fuzz,\n]\n", 1);
    try expect_count(.python, "pytestmark = [pytest.mark.skipif(a, reason=b)]\n", 1);
}

test "an empty pytestmark list is reported" {
    try expect_count(.python, "pytestmark = []\n", 1);
}

test "a pytestmark that is not a list literal is reported" {
    try expect_count(.python, "pytestmark = {pytest.mark.demo: 1, pytest.mark.e2e: 2}\n", 1);
    try expect_count(.python, "pytestmark = list(marks)\n", 1);
}

test "a pytestmark list a function mutates is reported" {
    const source = "pytestmark = [pytest.mark.demo, pytest.mark.e2e]\n\n\ndef add():\n    " ++
        "pytestmark.append(pytest.mark.fuzz)\n";

    try expect_count(.python, source, 1);
}

test "a pytestmark list rebound at module level is reported" {
    const source = "pytestmark = [pytest.mark.demo, pytest.mark.e2e]\npytestmark = " ++
        "[pytest.mark.fuzz, pytest.mark.e2e]\n";

    try expect_count(.python, source, 1);
}

test "a pytestmark list extended at module level is reported" {
    const source = "pytestmark = [pytest.mark.demo, pytest.mark.e2e]\npytestmark += " ++
        "[pytest.mark.fuzz]\n";

    try expect_count(.python, source, 1);
}

test "a list of two names under any other name is reported" {
    try expect_count(.python, "marks = [pytest.mark.demo, pytest.mark.e2e]\n", 1);
}

test "a python binding a function mutates is reported" {
    const source = "store = Store()\nother = Store()\n\n\ndef add():\n    store.add(1)\n    " ++
        "return other\n";

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "store") != null);
}

test "an array of atomics is interior mutable" {
    const source = "static HELD: [AtomicU32; 2] = [AtomicU32::new(0), AtomicU32::new(0)];\n";

    try expect_count(.rust, source, 1);
}

test "a local type with a cell field is interior mutable" {
    const source = "static HELD: Holder = Holder { value: Cell::new(0) };\n\nstruct Holder " ++
        "{\n    value: Cell<u32>,\n}\n\nstatic PLAIN: Plain = Plain { value: 0 " ++
        "};\n\nstruct Plain {\n    value: u32,\n}\n";

    try expect_count(.rust, source, 1);
}

test "an underscored go global holding a literal is reported" {
    try expect_count(.go, "package main\n\nvar _cache = []int{1, 2}\n", 1);
}

test "a go group reports every name past a call" {
    const source = "package main\n\nvar (\n\tfirst  = errors.New(\"one\")\n" ++
        "\tsecond = errors.New(\"two\")\n)\n";

    try expect_count(.go, source, 2);
}

test "an interior mutable static is reported" {
    try expect_count(.rust, "static MESSAGES: AtomicBool = AtomicBool::new(false);\n", 1);
}

test "a plain static is quiet" {
    try testing.expect_quiet(@This(), .rust, "static TEST_DIR: &'static str = \"tests\";\n");
}

test "a python union type alias is quiet" {
    const source = "HeaderValue = str | list[str] | tuple[str, ...]\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python tuple of type names is quiet" {
    try testing.expect_quiet(@This(), .python, "basestring = (str, bytes)\nintegers = (int,)\n");
}

test "a python binding bound once is a constant" {
    try testing.expect_quiet(@This(), .python, "enabled = True\nmissing = None\n");
}

test "a python binding a function rebinds is reported" {
    const source = "enabled = True\n\n\ndef toggle():\n    global enabled\n    enabled = False\n";

    try expect_count(.python, source, 1);
}

test "a python subscript target is quiet" {
    try testing.expect_quiet(@This(), .python, "import sys\n\nlocals()[\"name\"] = 1\n");
}

test "a module level augmented assignment is reported" {
    try expect_count(.python, "counter = 0\ncounter += 1\n", 1);
}

test "an augmented assignment binding an attribute is quiet" {
    try expect_count(.python, "flags = 0\nflags |= tb.TransferFlags.LINKED\n", 1);
}

test "a mutable static is reported" {
    const source = "static mut COUNTER: u32 = 0;\n\nfn f() {\n    let mut value = 1;\n}\n";

    try expect_count(.rust, source, 1);
}

test "a top level var is reported" {
    const source = "var counter: u32 = 0;\n\nfn f() void {\n    var value: u32 = 1;\n}\n";

    try expect_count(.zig, source, 1);
}

test "a strict comparison after a const enum binds no object" {
    const source = "export const enum State {\n    Idle,\n}\n\nfunction run(state) {\n" ++
        "    if (state === State.Idle) {\n        return 1;\n    }\n\n    const held = [];\n\n" ++
        "    return held;\n}\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a zig var in a struct declared inside a function is reported" {
    const source = "fn f() void {\n    const S = struct {\n        var hits: u32 = 0;\n    };\n" ++
        "    S.hits += 1;\n}\n\nfn Cache(comptime T: type) type {\n    return struct {\n" ++
        "        var cached: ?T = null;\n\n        fn get() u32 {\n" ++
        "            var local: u32 = 0;\n            local += 1;\n" ++
        "            return local;\n        }\n    };\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 3, 9 }, .{ 10, 9 } });
}

test "a zig var anchors on the var keyword whatever its modifiers" {
    const source = "pub var public: u32 = 0;\nthreadlocal var tls: u32 = 0;\n" ++
        "export var exported: u32 = 0;\nextern var external: u32;\n" ++
        "pub extern \"c\" var cext: u32;\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 1, 5 },
        .{ 2, 13 },
        .{ 3, 8 },
        .{ 4, 8 },
        .{ 5, 16 },
    });
}

test "a python local or attribute that shares a global's name is not the global" {
    const source = "shadowed = Thing()\nparam = Thing()\nattr = Thing()\n\n\ndef one():\n" ++
        "    shadowed = Thing()\n    shadowed.append(1)\n\n\ndef two(param):\n" ++
        "    param.append(1)\n\n\nclass K:\n    def m(self):\n        self.attr.append(1)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python global a function declares but only reads is quiet" {
    const source = "readonly = Thing()\n\n\ndef three():\n    global readonly\n" ++
        "    return readonly\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python global a function declares and assigns is reported" {
    const source = "count = Thing()\nother = Thing()\n\n\ndef bump():\n" ++
        "    global count, other\n    for count in range(3):\n        pass\n" ++
        "    other += 1\n";

    try expect_count(.python, source, 2);
}

test "a python bare annotation is not a binding" {
    const once = "handler: Handler\nhandler = make_handler()\n";
    const twice = "handler: Handler\nhandler = make_handler()\nhandler = other_handler()\n";

    try testing.expect_quiet(@This(), .python, once);
    try testing.expect_anchors(@This(), .python, twice, &.{.{ 2, 1 }});
}

test "a python name bound to a name or a tuple still reports when rebound or mutated" {
    const source = "current = default_handler\ncurrent_tuple = tuple()\n" ++
        "environment = os.environ\nquiet = default_handler\n\n\ndef four():\n" ++
        "    global current, current_tuple\n    current = 1\n    current_tuple = (1,)\n" ++
        "    environment.update(x=1)\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 } });
}

test "a python subscript or attribute store in a function mutates the global" {
    const source = "registry = Registry()\nremoved = Registry()\nheld = Registry()\n" ++
        "counted = Registry()\nread = Registry()\n\n\ndef five():\n    registry[0] = 1\n" ++
        "    del removed[0]\n    held.value = 2\n    counted[0] += 1\n" ++
        "    return read[0] == read.value\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 1 },
    });
}

test "a python subscript in an annotation is no store" {
    const quiet = [_][]const u8{
        "held = Mapped\n\n\ndef work():\n    class Row:\n        ident: held[int] = make()\n" ++
            "\n    return Row\n",
        "held = Mapped\n\n\ndef work(value):\n    local: held[int] = value\n    return local\n",
        "held = Mapped\n\n\ndef work(value: held[int] = None):\n    return value\n",
        "held = Mapped\n\n\ndef work(value):\n    local: str | held[int] = value\n" ++
            "    return local\n",
    };

    const stores = [_][]const u8{
        "held = make()\n\n\ndef work(value):\n    if value: held[0] = value\n",
        "held = make()\n\n\ndef work(value):\n    local = held[0] = value\n    return local\n",
        "held = make()\n\n\ndef work(value):\n    local, held[0] = value\n    return local\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
    for (stores) |source| try expect_count(.python, source, 1);
}

test "a python mutator called without the argument it needs changes nothing" {
    const quiet = [_][]const u8{
        "held = make()\n\n\ndef work():\n    return held.update()\n",
        "held = make()\n\n\ndef work():\n    return held.insert()\n",
    };

    const changes = [_][]const u8{
        "held = make()\n\n\ndef work(value):\n    held.update(value)\n",
        "held = make()\n\n\ndef work():\n    held.update(a=1)\n",
        "held = make()\n\n\ndef work():\n    held.clear()\n",
        "held = make()\n\n\ndef work():\n    return held.pop()\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
    for (changes) |source| try expect_count(.python, source, 1);
}

test "a python store into a local of the same name is quiet" {
    const source = "registry = Registry()\n\n\ndef five(registry):\n    registry[0] = 1\n\n\n" ++
        "def six():\n    registry = {}\n    registry.value = 2\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python chained assignment reports each bare target" {
    try testing.expect_anchors(@This(), .python, "a_chain = b_chain = []\n", &.{
        .{ 1, 1 },
        .{ 1, 11 },
    });
}

test "a python generator or iterator bound at module level is reported" {
    const source = "gen = (x for x in range(3))\npairs = zip(left, right)\npair = (x, y)\n" ++
        "mapped = pool.map(f, xs)\ncalled = (x for x in y).send\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 1, 1 }, .{ 2, 1 } });
}

test "a python name an enclosing function binds is not the global" {
    const enclosed = "items = Registry()\nhelper = Registry()\ncache = Registry()\n\n\n" ++
        "def outer():\n    items = []\n\n    def inner():\n        items.append(1)\n\n" ++
        "    def helper():\n        return 1\n\n    helper.calls = 2\n\n" ++
        "    for cache in sources():\n        cache.update(x=1)\n\n    inner()\n" ++
        "    return items\n";

    const free = "items = Registry()\n\n\ndef outer():\n    def inner():\n" ++
        "        items.append(1)\n\n    inner()\n";

    try testing.expect_quiet(@This(), .python, enclosed);
    try testing.expect_anchors(@This(), .python, free, &.{.{ 1, 1 }});
}

test "a rust static declared inside a function is reported" {
    const source = "use std::sync::atomic::{AtomicU32, Ordering};\n\nfn bump() -> u32 {\n" ++
        "    static COUNT: AtomicU32 = AtomicU32::new(0);\n    static mut HITS: u32 = 0;\n" ++
        "    static PLAIN: u32 = 0;\n    let mut local = PLAIN;\n    local += 1;\n" ++
        "    unsafe {\n        HITS += local;\n    }\n" ++
        "    COUNT.fetch_add(1, Ordering::Relaxed)\n}\n\nfn main() {\n" ++
        "    println!(\"{} {}\", bump(), std::thread::spawn(bump).join().unwrap());\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 4, 5 }, .{ 5, 5 } });
}

test "an odin declaration reports each name past its attributes" {
    const source = "package main\n\nfirst, second: int\nthird, fourth := 1, 2\n" ++
        "@private fifth: int = 0\n@(private) @(rodata) sixth := [2]int{1, 2}\n" ++
        "SEVENTH, EIGHTH :: 1, 2\n\ncount_calls :: proc() -> int {\n" ++
        "    @static calls: int\n    @(thread_local) per_thread: int\n" ++
        "    @(static) total, steps := 0, 0\n" ++
        "    @(static, rodata) table := [2]int{1, 2}\n    local := 0\n    calls += 1\n" ++
        "    total += calls\n    steps += 1\n" ++
        "    return calls + per_thread + total + steps + table[0] + local + first + " ++
        "second + third + fourth + fifth + sixth[0] + SEVENTH + EIGHTH\n}\n\n" ++
        "main :: proc() {\n    _ = count_calls()\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 3, 1 },
        .{ 3, 8 },
        .{ 4, 1 },
        .{ 4, 8 },
        .{ 5, 10 },
        .{ 10, 13 },
        .{ 11, 21 },
        .{ 12, 15 },
        .{ 12, 22 },
    });
}

test "a python global passed to next heappush shuffle or setattr is reported" {
    const source = "sequence = itertools.count(1)\njobs = load_jobs()\n" ++
        "cards = load_cards()\nstate = load_state()\nquiet = load_quiet()\n\n\n" ++
        "def run(job):\n    heapq.heappush(jobs, job)\n    random.shuffle(cards)\n" ++
        "    setattr(state, \"user\", 1)\n    return next(sequence), quiet\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 1 },
    });
}

test "a python deque queue contextvar or signal connect mutation is reported" {
    const source = "jobs = jobs_load()\nuser = ContextVar(\"user\")\n" ++
        "order_placed = Signal()\ncounts = load_counts()\n\n\n" ++
        "def run(job, value, receiver):\n    jobs.put(job)\n    user.set(value)\n" ++
        "    order_placed.connect(receiver)\n    counts.subtract(value)\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 1 },
    });
}

test "a python signal send console print or lock acquire is quiet" {
    const source = "order_placed = Signal()\nconsole = Console()\n" ++
        "lock = threading.Lock()\nstream = open_stream()\n\n\n" ++
        "def run(order, text):\n    order_placed.send(sender=None, order=order)\n" ++
        "    console.print(text)\n    lock.acquire()\n    stream.write(text)\n" ++
        "    return stream.read()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python mutation through an attribute or subscript of a global is reported" {
    const source = "state = State()\ntable = Table()\nby_key = ByKey()\n\n\n" ++
        "def run(item):\n    state.items.append(item)\n    table[0].append(item)\n" ++
        "    by_key[\"rows\"].update(item=item)\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
    });
}

test "a python whole expression decides whether a module binding is mutable" {
    const quiet = "rate = {\"a\": 1}[\"a\"]\nlookup = {\"a\": 1}.get(\"a\")\n" ++
        "same = [1, 2] == [1, 2]\nflag = 1 if [1, 2] else 0\n" ++
        "formatted = \"item %s\" % [1]\n";

    const mutable = "a_rows = ([1, 2])\nb_rows = given or []\nc_rows = given + [1]\n" ++
        "d_rows = 3 * [0]\ne_rows = sorted(names)\nf_rows = dict.fromkeys(names)\n" ++
        "g_rows = given | {\"a\": 1}\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, mutable, 7);
}

test "a python local bound by comprehension unpacking chain or lambda is quiet" {
    const source = "held = object()\n\n\ndef one(rows, row):\n    " ++
        "res = [held.append(1) for held in rows]\n    for (held, count) in rows:\n" ++
        "        held.append(count)\n    with opened() as (held, count):\n" ++
        "        held.append(count)\n    [held, count] = row\n    held.append(count)\n" ++
        "    first = held = row\n    held.append(1)\n    return res, first\n\n\n" ++
        "fn = lambda name, held: held.append(name)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python global rebound through a chain delete or tuple loop is reported" {
    const source = "first_g = object()\nsecond_g = object()\nthird_g = object()\n\n\n" ++
        "def run(value, rows):\n    global first_g, second_g, third_g\n" ++
        "    other = first_g = value\n    del other, second_g\n" ++
        "    for (third_g, count) in rows:\n        pass\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
    });
}

test "a django settings augmented assignment reports whatever its case or rhs" {
    const source = "from .base import *\n\nDATABASES |= other_databases()\n" ++
        "INSTALLED_APPS += EXTRA_APPS\n_private += more_items()\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 3, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
    });
}

test "a python name rebound through a later chained target is reported once" {
    const source = "first = handler = make()\nsecond = handler = make()\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 1, 9 }});
}

test "a python discard bound several times at module level is quiet" {
    const source = "_ = cache_warm()\n_ = routes_register()\n_ = []\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python mutable class attribute mutated by a method is reported" {
    const source = "class Cart:\n    items = []\n\n    def add(self, item):\n" ++
        "        self.items.append(item)\n\n\nclass Registry:\n    entries = {}\n\n" ++
        "    @classmethod\n    def put(cls, key, val):\n        cls.entries[key] = val\n\n\n" ++
        "class Log:\n    lines = []\n\n    def push(self, line):\n" ++
        "        Log.lines.append(line)\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 2, 5 },
        .{ 9, 5 },
        .{ 17, 5 },
    });
}

test "an unmutated or instance shadowed python class attribute is quiet" {
    const source = "class Order:\n    class Meta:\n        ordering = [\"created_at\"]\n\n\n" ++
        "class OrderForm:\n    fields = [\"name\", \"total\"]\n\n\nclass Migration:\n" ++
        "    operations = [create_model(\"Order\")]\n\n\nclass Cart:\n    items = []\n\n" ++
        "    def reset(self):\n        self.items = []\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python import fallback is exempt only when the except clause names ImportError" {
    const quiet = "try:\n    import fast\nexcept ImportError:\n    PARSERS = []\n\n" ++
        "try:\n    import other\nexcept ModuleNotFoundError:\n    LOADERS = []\n";

    const reported = "try:\n    work()\nexcept AttributeError:\n" ++
        "    # ImportError does not reach this handler.\n    PARSERS = []\n\n" ++
        "try:\n    work()\nexcept ValueError as ImportError:\n    LOADERS = []\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 2);
}

test "a python module name bound several times reports once at its first binding" {
    const source = "total = 0\ntotal = 1\ntotal = 2\n\n" ++
        "INSTALLED_APPS = [\"app\"]\nINSTALLED_APPS += [\"extra\"]\n" ++
        "INSTALLED_APPS += [\"debug\"]\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 1, 1 }, .{ 5, 1 } });
}

test "a python renamed or aliased stdlib constructor is reported" {
    const source = "import builtins as b\nimport collections as c\n" ++
        "from builtins import bytearray as ba, dict as d, list as mklist\n" ++
        "from builtins import sorted as sort_copy, zip as pair\n" ++
        "from collections import Counter as C, OrderedDict as OD\n" ++
        "from collections import defaultdict as dd, deque as queue\n\n" ++
        "make = queue\n\n" ++
        "a1 = queue()\n" ++
        "a2 = dd(list)\n" ++
        "a3 = dd.fromkeys(names)\n" ++
        "a4 = C()\n" ++
        "a5 = OD()\n" ++
        "a6 = OD.fromkeys(names)\n" ++
        "b1 = c.deque()\n" ++
        "b2 = c.defaultdict(list)\n" ++
        "b3 = c.Counter()\n" ++
        "b4 = c.OrderedDict()\n" ++
        "b5 = c.OrderedDict.fromkeys(names)\n" ++
        "c1 = mklist()\n" ++
        "c2 = d()\n" ++
        "c3 = d.fromkeys(names)\n" ++
        "c4 = ba()\n" ++
        "c5 = ba.fromhex(\"ff\")\n" ++
        "c6 = sort_copy(names)\n" ++
        "c7 = pair(left, right)\n" ++
        "d1 = b.list()\n" ++
        "d2 = b.dict.fromkeys(names)\n" ++
        "d3 = b.bytearray.fromhex(\"ff\")\n" ++
        "d4 = b.sorted(names)\n" ++
        "d5 = b.zip(left, right)\n" ++
        "e1 = make()\n\n\n" ++
        "class Cart:\n" ++
        "    items = queue()\n\n" ++
        "    def push(self, item):\n" ++
        "        self.items.append(item)\n";

    try expect_count(.python, source, 25);
}

test "a python non-stdlib import sharing a constructor name is quiet" {
    const quiet = "import collections.abc as cabc\nimport myapp as collections\n" ++
        "import other as c\n" ++
        "from .collections import deque as rel_deque\n" ++
        "from myapp import Counter, OrderedDict, defaultdict, deque, list\n\n" ++
        "def local_deque():\n" ++
        "    return 1\n\n" ++
        "a1 = deque()\n" ++
        "a2 = defaultdict(list)\n" ++
        "a3 = Counter()\n" ++
        "a4 = OrderedDict()\n" ++
        "a5 = list()\n" ++
        "a6 = collections.deque()\n" ++
        "a7 = c.deque()\n" ++
        "a8 = c.defaultdict(list)\n" ++
        "a9 = c.list()\n" ++
        "a10 = rel_deque()\n" ++
        "a11 = cabc.deque()\n" ++
        "a12 = local_deque()\n";

    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python global passed to a renamed mutator is reported and a foreign one is quiet" {
    const loud = "import bisect as bi\nimport builtins as b\nimport heapq as hq\n" ++
        "import random as rng\n" ++
        "from bisect import insort as insert_sorted\n" ++
        "from builtins import setattr as set_attr\n" ++
        "from heapq import heappush as push\n" ++
        "from random import shuffle as mix\n\n" ++
        "g1 = load_one()\ng2 = load_two()\ng3 = load_three()\ng4 = load_four()\n" ++
        "g5 = load_five()\ng6 = load_six()\ng7 = load_seven()\ng8 = load_eight()\n\n\n" ++
        "def run(item):\n" ++
        "    push(g1, item)\n" ++
        "    hq.heappush(g2, item)\n" ++
        "    insert_sorted(g3, item)\n" ++
        "    bi.insort(g4, item)\n" ++
        "    mix(g5)\n" ++
        "    rng.shuffle(g6)\n" ++
        "    set_attr(g7, \"x\", 1)\n" ++
        "    return b.next(g8)\n";

    const quiet = "import myapp as m\n" ++
        "from myapp import heappush, insort, setattr, shuffle\n\n" ++
        "g1 = load_one()\ng2 = load_two()\ng3 = load_three()\ng4 = load_four()\n" ++
        "g5 = load_five()\n\n\n" ++
        "def run(item):\n" ++
        "    heappush(g1, item)\n" ++
        "    insort(g2, item)\n" ++
        "    shuffle(g3)\n" ++
        "    setattr(g4, \"x\", 1)\n" ++
        "    m.shuffle(g5)\n";

    try expect_count(.python, loud, 8);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python name rebound after an import, def, or class at module level is reported" {
    const loud = "import json\njson = None\n\nfrom os import path\npath = \"x\"\n\n" ++
        "def helper():\n    pass\n\nhelper = None\n\nasync def worker():\n    pass\n\n" ++
        "worker = None\n\nclass Config:\n    pass\n\nConfig = None\n";

    const quiet = "try:\n    import fast\nexcept ImportError:\n    fast = None\n\n" ++
        "if cond:\n    def pick():\n        return 1\nelse:\n    pick = None\n\n" ++
        "if TYPE_CHECKING:\n    from typing import Protocol\nProtocol = object\n";

    try testing.expect_anchors(@This(), .python, loud, &.{
        .{ 2, 1 },
        .{ 5, 1 },
        .{ 10, 1 },
        .{ 15, 1 },
        .{ 20, 1 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python module binding mutated in place at module level is reported" {
    const loud = "INSTALLED_APPS = base_apps()\nINSTALLED_APPS.extend([\"debug_toolbar\"])\n" ++
        "MIDDLEWARE = base_middleware()\nMIDDLEWARE.append(\"cors\")\n" ++
        "DATABASES = base_databases()\nDATABASES.update({\"other\": {}})\n" ++
        "CACHES = base_caches()\nCACHES[\"default\"] = {}\n" ++
        "LOGGING = base_logging()\ndel LOGGING[\"root\"]\n" ++
        "obj = make_obj()\nobj.attr = 1\n" ++
        "names = load_names()\nnames.pop(\"NOT_READY\", None)\n" ++
        "jobs = load_jobs()\nheapq.heappush(jobs, 1)\n";

    const quiet = "items = make_items()\n\nclass Box:\n    items = make_other()\n" ++
        "    items.append(1)\n\nheld = make_held()\n" ++
        "res = tuple(held.append(1) for held in rows)\n";

    try testing.expect_anchors(@This(), .python, loud, &.{
        .{ 1, 1 },
        .{ 3, 1 },
        .{ 5, 1 },
        .{ 7, 1 },
        .{ 9, 1 },
        .{ 11, 1 },
        .{ 13, 1 },
        .{ 15, 1 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python module slice of a named mutable binding is reported" {
    const loud = "ITEMS = []\n" ++
        "SLICE_NAME = ITEMS[:]\n" ++
        "SLICE_PART = ITEMS[1:]\n" ++
        "ALIAS = ITEMS\n" ++
        "SLICE_ALIAS = ALIAS[:]\n" ++
        "SLICE_CHAIN = SLICE_NAME[:]\n" ++
        "BUILT = list(\"abc\")\n" ++
        "SLICE_BUILT = BUILT[1:]\n" ++
        "TYPED: list[int] = [1, 2]\n" ++
        "SLICE_TYPED = TYPED[:1]\n" ++
        "RAW = bytearray(b\"ab\")\n" ++
        "SLICE_RAW = RAW[1:]\n";

    const quiet = "TUPLE = (1, 2)\n" ++
        "SLICE_TUPLE = TUPLE[:]\n" ++
        "TEXT = \"abc\"\n" ++
        "SLICE_TEXT = TEXT[1:]\n" ++
        "BYTES = b\"abc\"\n" ++
        "SLICE_BYTES = BYTES[:]\n";

    try testing.expect_anchors(@This(), .python, loud, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 5, 1 },
        .{ 6, 1 },
        .{ 7, 1 },
        .{ 8, 1 },
        .{ 9, 1 },
        .{ 10, 1 },
        .{ 11, 1 },
        .{ 12, 1 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript declaration lists and destructuring report once per bound name" {
    const source =
        \\let a = 1, b = 2;
        \\var [p, q] = arr;
        \\let { x, y } = o;
        \\export var e = 1, f = 2;
        \\const c = 1, d = [];
        \\const g = [], h = {};
        \\export let solo = 1;
        \\let { key: renamed, other: second } = obj;
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 1, 5 },
        .{ 1, 12 },
        .{ 2, 6 },
        .{ 2, 9 },
        .{ 3, 7 },
        .{ 3, 10 },
        .{ 4, 12 },
        .{ 4, 19 },
        .{ 5, 14 },
        .{ 6, 7 },
        .{ 6, 15 },
        .{ 7, 8 },
        .{ 8, 12 },
        .{ 8, 28 },
    });
}

test "javascript const mutability reads the whole expression and ignores non-declarations" {
    const reported =
        \\const a = /* c */ [];
        \\const b = /*@__PURE__*/ new Map();
        \\const c = ([]);
        \\const d = <number[]>[];
        \\const e = "x" as const
        \\const f = { y: 2 }
        \\declare const s: unknown
        \\const t = [1]
        \\const enum K {
        \\    A,
        \\}
        \\const z = {}
        \\function fn<const T>(x: T) { return x }
        \\const q = []
        \\
    ;

    const quiet =
        \\const a = [1, 2].join(",");
        \\const b = { a: 1 }.a;
        \\const { baz: { foo2 = [1] } } = foo;
        \\interface I {
        \\    a: string;
        \\    var: string;
        \\}
        \\enum E {
        \\    let = "let",
        \\}
        \\export { let_builder as let, var_builder as var };
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 4, 1 },
        .{ 6, 1 },
        .{ 8, 1 },
        .{ 12, 1 },
        .{ 14, 1 },
    });
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "javascript var hoists out of module blocks while block and loop let stay quiet" {
    const reported =
        \\if (c) { var a = 1; }
        \\try { var m = require("m"); } catch (e) {}
        \\switch (k) { case 1: var z = 1; }
        \\for (const k of ks) { var acc = k; }
        \\for (var i = 0; i < 3; i++) {}
        \\for (var item of ks) {}
        \\
    ;

    const quiet =
        \\for (let i = 0; i < 3; i++) {}
        \\for (let v of [1, 2]) {}
        \\if (c) { let local = 1; }
        \\function f() {
        \\    if (c) { var inner = 1; }
        \\    let local = 2;
        \\    const arr = [];
        \\    return local + arr.length;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 1, 10 },
        .{ 2, 7 },
        .{ 3, 22 },
        .{ 4, 23 },
        .{ 5, 6 },
        .{ 6, 6 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript new expressions, allocations, stateful regex and logical expressions report" {
    const reported =
        \\const a = new Foo();
        \\const b = new Date();
        \\const c = new RegExp(s);
        \\const d = Array.from(y);
        \\const e = /x/g;
        \\const f = /x/y;
        \\const g = cond ? [] : {};
        \\const h = fallback || [];
        \\const i = maybe ?? {};
        \\const j = cond && [];
        \\const k = Object.create(null);
        \\
    ;

    const quiet =
        \\const a = /x/i;
        \\const b = [1, 2] ? 1 : 0;
        \\const c = [] && 1;
        \\const d = Object.freeze(new Foo());
        \\const e = Object.freeze(Array.from(y));
        \\
    ;

    try expect_count(.javascript, reported, 11);
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "javascript module host stores, namespaces, static fields, default export and ambient" {
    const reported =
        \\globalThis.x = 1;
        \\window.y = 2;
        \\globalThis.x = 3;
        \\global["z"] = 4;
        \\Object.defineProperty(window, "p", { value: 1 });
        \\namespace N {
        \\    export let count = 0;
        \\    export const items = [];
        \\}
        \\class A {
        \\    static cache = [];
        \\    static readonly seen = new Set();
        \\    static slot: number;
        \\    static MAX = 10;
        \\    static frozen = Object.freeze([]);
        \\    static readonly fixed: number;
        \\    items = [];
        \\}
        \\export default [];
        \\
    ;

    const quiet =
        \\declare let ambientLet: number;
        \\declare var ambientVar: number;
        \\declare global {
        \\    var g: number;
        \\}
        \\declare namespace D {
        \\    export let x: number;
        \\}
        \\declare class C {
        \\    static cache: number[];
        \\}
        \\class Box {
        \\    declare static ext: number;
        \\}
        \\dom.window.x = 1;
        \\function run() {
        \\    window.x = 1;
        \\    return class { static local = []; };
        \\}
        \\export default Object.freeze([]);
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 4, 1 },
        .{ 5, 23 },
        .{ 7, 12 },
        .{ 8, 12 },
        .{ 11, 12 },
        .{ 12, 21 },
        .{ 13, 12 },
        .{ 19, 8 },
    });
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "javascript module stores to undeclared identifiers report once per name" {
    const reported =
        \\undeclaredTop = 1;
        \\undeclaredTop += 2;
        \\undeclaredTop++;
        \\compoundOnly ||= 3;
        \\counterOnly++;
        \\[destrA, destrB] = [1, 2];
        \\({ x: destrC, destrD } = obj);
        \\for (loopKey in obj) {}
        \\for (loopVal of xs) {}
        \\destrA = 9;
        \\
    ;

    const quiet =
        \\declare var __DEV__: boolean;
        \\declare global {
        \\    var __TEST__: boolean;
        \\    let __LET__: number;
        \\}
        \\__DEV__ = true;
        \\__TEST__ = false;
        \\__LET__ = 1;
        \\if (typeof window === "undefined") window = {};
        \\with (obj) {
        \\    maybeProp = 1;
        \\}
        \\function f() {
        \\    undeclaredInFn = 1;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 1, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
        .{ 6, 2 },
        .{ 6, 10 },
        .{ 7, 7 },
        .{ 7, 15 },
        .{ 8, 6 },
        .{ 9, 6 },
    });
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 1, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
        .{ 6, 2 },
        .{ 6, 10 },
        .{ 7, 7 },
        .{ 7, 15 },
        .{ 8, 6 },
        .{ 9, 6 },
    });
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "go var declaration lists and grouped lists report every non-discard name" {
    const source =
        \\package main
        \\
        \\var a int
        \\var b, c int
        \\var _, d = 1, 2
        \\var (
        \\    g, h = 1, 2
        \\    _, i = 4, 5
        \\    quietFlag, jsonFlag, anonFlag bool
        \\)
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 3, 1 },
        .{ 4, 5 },
        .{ 4, 8 },
        .{ 5, 8 },
        .{ 7, 5 },
        .{ 7, 8 },
        .{ 8, 8 },
        .{ 9, 5 },
        .{ 9, 16 },
        .{ 9, 26 },
    });
}

test "python tuple, list, parenthesized, and starred module targets report" {
    const source =
        \\a, b = [], {}
        \\[c, d] = [[], []]
        \\first, second = make()
        \\(e) = []
        \\g, *h = 1, 2, 3
        \\x, y = 1, []
        \\
        \\
        \\def mutate():
        \\    second.append(1)
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 1, 4 },
        .{ 2, 2 },
        .{ 2, 5 },
        .{ 3, 8 },
        .{ 4, 2 },
        .{ 5, 5 },
        .{ 6, 4 },
    });
}

test "python and odin anchor the first name on the name itself" {
    const source_python =
        \\ROWS = [
        \\    1,
        \\    2,
        \\]
        \\b = c = []
        \\
        \\
        \\class Box:
        \\    items = []
        \\
        \\    def add(self):
        \\        self.items.append(1)
        \\
    ;

    var py_findings = try testing.analyze(@This(), .python, source_python);
    defer py_findings.deinit();

    try std.testing.expectEqual(@as(u32, 4), py_findings.count());
    try std.testing.expectEqualStrings("ROWS", py_findings.span(0).text(source_python));
    try std.testing.expectEqualStrings("b", py_findings.span(1).text(source_python));
    try std.testing.expectEqualStrings("c", py_findings.span(2).text(source_python));
    try std.testing.expectEqualStrings("items", py_findings.span(3).text(source_python));

    const odin = "package main\n\nb: int = 1\nd, e: int\n";
    var odin_findings = try testing.analyze(@This(), .odin, odin);
    defer odin_findings.deinit();

    try std.testing.expectEqual(@as(u32, 3), odin_findings.count());
    try std.testing.expectEqualStrings("b", odin_findings.span(0).text(odin));
    try std.testing.expectEqualStrings("d", odin_findings.span(1).text(odin));
    try std.testing.expectEqualStrings("e", odin_findings.span(2).text(odin));
}

test "odin blank identifier is exempt at package scope" {
    const source = "package main\n\n_ := 1\n_: int\n_, h := 1, 2\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 5, 4 }});
}

test "javascript Object.assign and Object.defineProperties report once per property" {
    const source =
        \\Object.assign(window, { xx: 1, yy: 2 });
        \\Object.defineProperties(globalThis, { aa: { value: 1 }, bb: { value: 2 } });
        \\Object.assign(globalThis, { z: 1 });
        \\globalThis.z = 2;
        \\globalThis.y = 1;
        \\Object.defineProperty(globalThis, "y", { value: 2 });
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 1, 15 },
        .{ 1, 15 },
        .{ 2, 25 },
        .{ 2, 25 },
        .{ 3, 15 },
        .{ 5, 1 },
    });
}

test "rust static typed by a local type alias of Mutex or Atomic reports" {
    const source =
        \\type Registry = Mutex<Vec<u32>>;
        \\type Count = AtomicU32;
        \\type Outer = Count;
        \\static R: Registry = Mutex::new(Vec::new());
        \\static C: Outer = AtomicU32::new(0);
        \\type Plain = Vec<u32>;
        \\static P: Plain = Vec::new();
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 4, 1 }, .{ 5, 1 } });
}

test "typescript readonly annotations and as const values are quiet" {
    const quiet =
        \\const COLORS = ["red", "green"] as const;
        \\const c: readonly number[] = [1, 2];
        \\const d: ReadonlyArray<number> = [1, 2];
        \\const e: ReadonlyMap<string, number> = new Map();
        \\export const o: Readonly<Record<string, number>> = {};
        \\const s: ReadonlySet<string> = new Set();
        \\const obj: { readonly a: number; readonly b: string } = { a: 1, b: "x" };
        \\export default ["a", "b"] as const;
        \\class A {
        \\    static readonly items: readonly number[] = [1, 2];
        \\    static readonly tags = ["x"] as const;
        \\}
        \\
    ;

    const reported =
        \\let mut_ro: readonly number[] = [1, 2];
        \\const cast_away = (["a"] as const) as string[];
        \\const partial_obj: { readonly a: number; b: number } = { a: 1, b: 2 };
        \\
    ;

    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 1 },
    });
}

test "javascript Object.keys, structuredClone, Buffer, and Array.fill report" {
    const source =
        \\const a = Object.keys(o);
        \\const b = Object.values(o);
        \\const c = Object.entries(o);
        \\const d = Object.fromEntries(e);
        \\const f = structuredClone(o);
        \\const g = Buffer.from("x");
        \\const h = Buffer.alloc(4);
        \\const i = new Array(256).fill(0);
        \\
    ;

    try expect_count(.javascript, source, 8);
}

test "python module bindings through for, with, and walrus report" {
    const source =
        \\COUNT = 0
        \\for COUNT in range(3):
        \\    pass
        \\HANDLE = None
        \\with io.StringIO() as HANDLE:
        \\    pass
        \\for ITEM in range(2):
        \\    pass
        \\ITEM = 5
        \\with io.StringIO() as STREAM:
        \\    pass
        \\STREAM = None
        \\print(SEEN := [])
        \\SEEN.append(2)
        \\if (CACHE := []) is not None:
        \\    CACHE.append(1)
        \\
    ;

    const quiet =
        \\for ONLY_ONCE in range(2):
        \\    pass
        \\with io.StringIO() as ONLY_CTX:
        \\    pass
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 1 },
        .{ 4, 1 },
        .{ 7, 5 },
        .{ 10, 23 },
        .{ 13, 7 },
        .{ 15, 5 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

fn build_binding_lines(gpa: std.mem.Allocator, line_count: u32) ![]u8 {
    assert(line_count > 0);
    assert(line_count <= 16_000);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    for (0..line_count) |index| {
        try out.writer.print("y{d} = 1\n", .{index});
    }

    return out.toOwnedSlice();
}

fn expect_large_python_quiet(gpa: std.mem.Allocator, io: std.Io, line_count: u32) !void {
    assert(line_count > 0);
    assert(line_count <= 16_000);

    const Analysis = @import("../analysis.zig");
    const Document = @import("../../linter.zig").Document;
    const Limits = @import("../../limits.zig");
    const Rules = @import("../../rules.zig");
    const Settings = @import("../../linter.zig").Settings;
    const source = try build_binding_lines(gpa, line_count);
    defer gpa.free(source);

    const limits = Limits.default;
    var analysis: Analysis = undefined;

    try analysis.init(gpa, io, &limits.analysis());
    defer analysis.deinit(gpa);

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var settings = Settings.default;

    settings.rules.insert(rules.registry.index_of("TS005").?);

    var document: Document = try .init(gpa, &limits.document());
    defer document.deinit(gpa);

    var reader: std.Io.Reader = .fixed(source);

    try document.file.text_read(&reader, null);

    document.state.language = .python;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expectEqual(@as(u32, 0), document.state.diagnostics.count());
}

test "python module binding scan stays linear for large modules" {
    try expect_large_python_quiet(std.testing.allocator, std.testing.io, 4_000);

    try testing.expect_linear(&.{
        .code = "TS005",
        .count = 1_000,
        .language = .python,
        .path = "/large.py",
        .source_of = build_binding_lines,
    });
}

test "TIGER-414 a class attribute bound through a target list reports" {
    const loud = [_][]const u8{
        "class Cart:\n" ++
            "    items, tags = [], []\n" ++
            "    def add(self, item):\n" ++
            "        self.items.append(item)\n",
        "class Cart:\n" ++
            "    items, tags = [], []\n" ++
            "    def add(self, item):\n" ++
            "        self.tags.append(item)\n",
        "class Cart:\n" ++
            "    [items, tags] = [[], []]\n" ++
            "    def add(self, item):\n" ++
            "        self.items.append(item)\n",
        "class Cart:\n" ++
            "    items, tags = [], []\n" ++
            "    def add(self, item):\n" ++
            "        Cart.items.append(item)\n",
        "class Cart:\n" ++
            "    size, *items = 1, 2, 3\n" ++
            "    def add(self, item):\n" ++
            "        self.items.append(item)\n",
        "class Cart:\n" ++
            "    (size, (items, tags)) = 1, ([], ())\n" ++
            "    def add(self, item):\n" ++
            "        self.items.append(item)\n",
    };

    const quiet = [_][]const u8{
        "class Cart:\n" ++
            "    items, tags = [], []\n" ++
            "    def add(self, item):\n" ++
            "        return self.items + self.tags\n",
        "class Cart:\n" ++
            "    size, items = [], 1\n" ++
            "    def add(self, item):\n" ++
            "        self.items += item\n",
        "class Cart:\n" ++
            "    items, tags = [], ()\n" ++
            "    def add(self, item):\n" ++
            "        self.tags += (item,)\n",
    };

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-761 a name bound twice by definitions or imports reports once" {
    const loud = [_][]const u8{
        "def helper():\n" ++
            "    return 1\n" ++
            "def helper():\n" ++
            "    return 2\n",
        "class Config:\n" ++
            "    pass\n" ++
            "class Config(Config):\n" ++
            "    pass\n",
        "import json\n" ++
            "def json():\n" ++
            "    pass\n",
        "import json\n" ++
            "from simplejson import json\n",
        "def Config():\n" ++
            "    pass\n" ++
            "class Config:\n" ++
            "    pass\n",
        "import json\n" ++
            "import simplejson as json\n",
        "import json\n" ++
            "def drop():\n" ++
            "    global json\n" ++
            "    json = None\n",
        "class Foo:\n" ++
            "    pass\n" ++
            "def drop():\n" ++
            "    global Foo\n" ++
            "    Foo = None\n",
        "from lib import make\n" ++
            "@make.register\n" ++
            "def make():\n" ++
            "    pass\n",
        "import json\n" ++
            "json = None\n",
    };

    const quiet = [_][]const u8{
        "import json\n" ++
            "import json\n",
        "import os\n" ++
            "import os.path\n",
        "import os.path as path\n" ++
            "from os import path\n",
        "import a.b\n" ++
            "import a.c\n",
        "from . import views\n" ++
            "from . import views\n",
        "try:\n" ++
            "    import json\n" ++
            "except ImportError:\n" ++
            "    import simplejson as json\n",
        "if ready:\n" ++
            "    def helper():\n" ++
            "        pass\n" ++
            "else:\n" ++
            "    def helper():\n" ++
            "        pass\n",
        "from typing import overload\n" ++
            "@overload\n" ++
            "def f(x: int): ...\n" ++
            "@overload\n" ++
            "def f(x: str): ...\n" ++
            "def f(x): ...\n",
        "def f():\n" ++
            "    pass\n" ++
            "f.short_description = \"x\"\n",
        "import settings\n" ++
            "settings.DEBUG = True\n",
        "def _():\n" ++
            "    pass\n" ++
            "def _():\n" ++
            "    pass\n",
        "import json\n" ++
            "def f():\n" ++
            "    json = None\n" ++
            "    return json\n",
    };

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-770 a Final annotation does not hide a mutation" {
    const loud = [_][]const u8{
        "from typing import Final\n" ++
            "NAMES: Final = names_of()\n" ++
            "NAMES.pop(\"a\", None)\n",
        "import typing\n" ++
            "STATE: typing.Final = make()\n" ++
            "STATE[\"a\"] = 1\n",
        "from typing import Final\n" ++
            "STATE: Final = make()\n" ++
            "del STATE[\"a\"]\n",
        "from typing import Final\n" ++
            "HEAP: Final = load()\n" ++
            "def f(item):\n" ++
            "    HEAP.append(item)\n",
    };

    const quiet = [_][]const u8{
        "from typing import Final\n" ++
            "LIMIT: Final = load()\n" ++
            "print(LIMIT)\n",
        "from typing import TypeAlias\n" ++
            "Rows: TypeAlias = list[int]\n",
    };

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-810 a slice reads the element its name receives" {
    const loud = [_][]const u8{
        "ITEMS, OTHER = [], ()\nVIEW = ITEMS[:]\n",
        "[ITEMS] = [[]]\nVIEW = ITEMS[:]\n",
        "FIRST, *ITEMS = 1, 2, 3\nVIEW = ITEMS[:]\n",
        "ITEMS = []\nVIEW = ITEMS[:]\n",
    };

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try expect_count(.python, source, 2);
    }

    try expect_count(.python, "ITEMS, OTHER = [], ()\nVIEW = OTHER[:]\n", 1);
    try testing.expect_quiet(@This(), .python, "A, B = pair()\nVIEW = A[:]\n");
}

test "TIGER-1541 a walrus in a default or a class base binds the module name" {
    const loud = [_][]const u8{
        "def f(x=(SEEN := [])):\n" ++
            "    return x\n",
        "def f(x=(LIMIT := 1)):\n" ++
            "    return x\n" ++
            "LIMIT = 2\n",
        "class A(BASE := object):\n" ++
            "    pass\n" ++
            "BASE = int\n",
        "F = (lambda x=(LIMIT := 1): x)\n" ++
            "LIMIT = 2\n",
        "def f(*, x=(LIMIT := 1)):\n" ++
            "    return x\n" ++
            "LIMIT = 2\n",
    };

    const quiet = [_][]const u8{
        "def f():\n" ++
            "    return (LIMIT := 1)\n" ++
            "LIMIT = 2\n",
        "F = lambda x: (LIMIT := x)\n" ++
            "LIMIT = 2\n",
        "def f():\n" ++
            "    def g(x=(LIMIT := 1)):\n" ++
            "        return x\n" ++
            "    return g\n" ++
            "LIMIT = 2\n",
        "def f(x=(LIMIT := 1)):\n" ++
            "    return x\n",
    };

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-1701 parentheses around a receiver change nothing" {
    const loud = [_][]const u8{
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE).append(item)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE.items).append(item)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    ((STATE)).append(item)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE)[0] = item\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE).user = item\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    del (STATE)[0]\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE)[0] += item\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    next((STATE))\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    return (STATE).pop()\n",
        "ITEMS = make()\n" ++
            "(ITEMS).append(1)\n",
        "class Cart:\n" ++
            "    items = []\n" ++
            "    def add(self, item):\n" ++
            "        (self.items).append(item)\n",
        "class Cart:\n" ++
            "    items = []\n" ++
            "    def add(self, item):\n" ++
            "        (self).items.append(item)\n",
        "class Cart:\n" ++
            "    items = []\n" ++
            "    def add(self, item):\n" ++
            "        (self.items)[0] = item\n",
    };

    const quiet = [_][]const u8{
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (other).append(item)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    print(STATE)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    make(STATE).append(item)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (STATE, other)\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    return (STATE).copy()\n",
        "STATE = state_make()\n" ++
            "def f(item, other):\n" ++
            "    (other or STATE).append(item)\n",
        "class Cart:\n" ++
            "    items = []\n" ++
            "    def add(self, item):\n" ++
            "        (self.items) = item\n",
        "class Cart:\n" ++
            "    items = []\n" ++
            "    def add(self, item):\n" ++
            "        make(self).items.append(item)\n",
    };

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .python, source);
    }
}

test "an odin variable whose attribute stands on the line above is reported" {
    const source =
        \\package p
        \\
        \\@(private)
        \\one: int = 0
        \\
        \\@(private = "file")
        \\two := 0
        \\
        \\@private
        \\three, four := 1, 2
        \\
        \\@(private)
        \\@(thread_local)
        \\five: int
        \\
        \\@(private) // shared
        \\six: int
        \\
        \\@(rodata)
        \\seven := [2]int{1, 2}
        \\
        \\@(private)
        \\@(rodata)
        \\eight := [2]int{1, 2}
        \\
        \\@(private)
        \\LIMIT :: 4
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 4, 1 },
        .{ 7, 1 },
        .{ 10, 1 },
        .{ 10, 8 },
        .{ 14, 1 },
        .{ 17, 1 },
    });
}

test "an odin variable in a file scope when block is reported" {
    const source =
        \\package p
        \\
        \\import "core:fmt"
        \\
        \\when ODIN_OS == .Linux {
        \\    typed: int = 0
        \\    inferred := 0
        \\    first, second := 1, 2
        \\    LIMIT :: 4
        \\
        \\    when ODIN_DEBUG {
        \\        nested := 1
        \\    }
        \\
        \\    show :: proc() {
        \\        local := 1
        \\        fmt.println(local)
        \\    }
        \\} else {
        \\    @(private)
        \\    other := 1
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 8, 12 },
        .{ 12, 9 },
        .{ 21, 5 },
    });
}

test {
    _ = @import("no_mutable_globals_test.zig");
}
