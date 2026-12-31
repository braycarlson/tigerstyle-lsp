const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const member_index = @import("../assertion.zig").member_index;
const no_recursion = @import("no_recursion.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const BindingWrites = @import("../binding_writes.zig");
const Context = @import("../context.zig");
const ExtraGraph = no_recursion.ExtraGraph;
const Span = scylla.Span;
const Write = BindingWrites.Write;
const ZigKind = scylla.zig.Kind;
const ZigView = scylla.zig.View;
const frame_depth_max = scylla.limits.parse_depth_max;
const parameter_count_max = scylla.limits.parameter_count_max;

const StepCounters = struct {
    hop_count: u32 = 0,
    step_count: u32 = 0,
};

const ZigConstStep = union(enum) {
    field: Span,
    index: ?u32,
};

const ZigExprList = struct {
    count: u32 = 0,
    items: [zig_table_targets_max]ZigView = undefined,

    fn push(list: *ZigExprList, item: ZigView) void {
        assert(list.count <= zig_table_targets_max);
        assert(item.index() < item.tree.count());

        for (list.items[0..list.count]) |existing| {
            if (existing.index() == item.index()) return;
        }

        if (list.count >= zig_table_targets_max) return;

        list.items[list.count] = item;
        list.count += 1;
    }
};

const ZigExprOutcome = union(enum) {
    base: ZigType,
    failed,
    next: ZigView,
};

const ZigStdCallee = enum(u8) {
    list,
    map_kv,
    map_string,
    none,
    segmented_list,
};

const ZigStdKind = enum(u8) {
    entry_iterator,
    list,
    map,
    map_entry,
    none,
    segmented_list,
    value_iterator,
};

const ZigStep = union(enum) {
    element,
    field: Span,
    method_call: Span,
    switch_case: u32,
};

const ZigSwitchCapture = struct {
    is_else: bool,
    scrutinee: ZigView,
};

const ZigType = struct {
    container_node: u32,
    index_depth: u8 = 0,
    key_node: u32 = zig_container_none,
    outer_depth: u8 = 0,
    std_kind: ZigStdKind = .none,

    fn plain(container_node: u32, index_depth: u8) ZigType {
        assert(container_node < zig_container_none);

        return .{ .container_node = container_node, .index_depth = index_depth };
    }

    fn in_a_slice(held: ZigType, levels: u8) ZigType {
        assert(held.container_node < zig_container_none or held.std_kind != .none);

        var result = held;

        if (held.std_kind == .none) {
            result.index_depth +|= levels;
        } else {
            result.outer_depth +|= levels;
        }

        assert(result.std_kind == held.std_kind);

        return result;
    }

    fn iterator(node: u32) ZigType {
        assert(node < zig_container_none);

        return .{ .container_node = node, .std_kind = .value_iterator };
    }
};

const ZigAssignmentQuery = struct {
    binding: u32,
    call: ZigView,
    field_name: ?[]const u8,
};

const ZigLocalAssignment = union(enum) {
    direct: ZigView,
    none,
    whole: ZigView,
};

const alias_hop_max: u32 = 4;
const expression_step_max: u32 = 16;
const forwarding_builtin = "@call";
const type_peel_max: u32 = 8;
const type_word = "type";
const write_step_max: u32 = 256;
const zig_branch_work_max: u32 = 16;
const zig_container_none: u32 = std.math.maxInt(u32);
const zig_index_bytes_max: u32 = 32;
const zig_table_targets_max: u32 = 32;
const zig_allocation_slice_calls = [_][]const u8{ "alloc", "allocSentinel", "dupe", "dupeZ" };
const zig_cast_builtins = [_][]const u8{ "@alignCast", "@constCast", "@volatileCast" };
const zig_diverging_builtins = [_][]const u8{ "@compileError", "@panic" };
const zig_diverging_idents = [_][]const u8{ "null", "undefined" };

const zig_std_array_list_members = [_][]const u8{
    "Aligned",
    "AlignedManaged",
    "Managed",
    "Unmanaged",
};

const zig_std_entry_key_fields = [_][]const u8{ "key", "key_ptr" };
const zig_std_entry_value_fields = [_][]const u8{ "value", "value_ptr" };

const zig_std_list_element_calls = [_][]const u8{
    "get",
    "getLast",
    "getLastOrNull",
    "last",
    "orderedRemove",
    "pop",
    "swapRemove",
};

const zig_std_list_names = [_][]const u8{
    "ArrayList",
    "ArrayListAligned",
    "ArrayListAlignedUnmanaged",
    "ArrayListUnmanaged",
    "BoundedArray",
    "BoundedArrayAligned",
    "MultiArrayList",
};

const zig_std_list_self_calls = [_][]const u8{
    "clone",
    "fromOwnedSlice",
    "init",
    "initBuffer",
    "initCapacity",
    "moveToUnmanaged",
    "toManaged",
};

const zig_std_list_slice_calls = [_][]const u8{
    "constSlice",
    "slice",
    "toOwnedSlice",
    "toOwnedSliceSentinel",
};

const zig_std_map_entry_calls = [_][]const u8{
    "fetchOrderedRemove",
    "fetchRemove",
    "fetchSwapRemove",
    "getEntry",
    "getEntryAdapted",
    "getOrPut",
    "getOrPutAssumeCapacity",
    "getOrPutValue",
};

const zig_std_map_get_calls = [_][]const u8{ "get", "getAdapted", "getPtr", "getPtrAdapted" };
const zig_std_map_iterator_calls = [_][]const u8{ "keyIterator", "valueIterator" };

const zig_std_map_kv_names = [_][]const u8{
    "ArrayHashMap",
    "ArrayHashMapUnmanaged",
    "AutoArrayHashMap",
    "AutoArrayHashMapUnmanaged",
    "AutoHashMap",
    "AutoHashMapUnmanaged",
    "EnumMap",
    "HashMap",
    "HashMapUnmanaged",
};

const zig_std_map_self_calls = [_][]const u8{ "clone", "init", "initContext" };
const zig_std_map_slice_calls = [_][]const u8{ "keys", "values" };

const zig_std_map_string_names = [_][]const u8{
    "StringArrayHashMap",
    "StringArrayHashMapUnmanaged",
    "StringHashMap",
    "StringHashMapUnmanaged",
};

const zig_std_segment_element_calls = [_][]const u8{ "at", "pop", "uncheckedAt" };
const zig_std_segment_iterator_calls = [_][]const u8{ "constIterator", "iterator" };

comptime {
    assert(@sizeOf(ZigType) <= 16);
}

pub fn edges_collect(context: *const Context, extra: *ExtraGraph) void {
    assert(context.front.language == .zig);
    assert(extra.edge_count == 0);

    if (context.tables.functions().len == 0) return;

    for (context.front.nodes_of(.call)) |node| {
        call_visit(context, extra, context.view(node).zig);
    }
}

pub fn call_visit(context: *const Context, extra: *ExtraGraph, call_view: ZigView) void {
    assert(context.front.language == .zig);
    assert(call_view.kind() == .call or call_view.kind() == .builtin_call);

    const caller = no_recursion.owner_function_row(
        context,
        context.view(call_view.index()),
    ) orelse return;
    const call = call_view.as_call() orelse return;

    const target_expression: ZigView = if (call_view.kind() == .builtin_call) blk: {
        const name_position = call.name_token() orelse return;
        const name = call_view.token_at(name_position).text(context.source);
        if (!std.mem.eql(u8, name, forwarding_builtin)) return;

        var arguments = call.arguments();
        _ = arguments.next() orelse return;
        break :blk arguments.next() orelse return;
    } else call.callee() orelse return;

    if (zig_local_assigned_resolve(context, extra, .{
        .call = call_view,
        .caller = caller,
        .target = target_expression,
    })) return;

    const resolved = zig_table_resolve_exprs(context, target_expression);
    var pushed = false;

    for (resolved.items[0..resolved.count]) |candidate| {
        const target = zig_callee_resolve(context, candidate) orelse continue;
        extra.push(context, .{ .call = call_view.span(), .source = caller, .target = target });
        pushed = true;
    }

    if (pushed) return;

    const target = zig_callee_resolve(context, target_expression) orelse return;
    extra.push(context, .{ .call = call_view.span(), .source = caller, .target = target });
}

fn zig_local_assigned_resolve(
    context: *const Context,
    extra: *ExtraGraph,
    options: struct { call: ZigView, caller: u32, target: ZigView },
) bool {
    assert(context.front.language == .zig);
    assert(options.call.span().end() <= context.source.len);

    const unwrapped = zig_unwrap_callable(options.target);
    const block = zig_enclosing_block(options.call) orelse return false;

    if (unwrapped.kind() == .identifier_node) {
        const bound = zig_local_mutable_binding(context, unwrapped) orelse return false;
        const assigned = zig_latest_assignment(context, block, &.{
            .binding = bound,
            .call = options.call,
            .field_name = null,
        });

        return switch (assigned) {
            .direct => |value| zig_push_resolved_candidate(context, extra, .{
                .call_span = options.call.span(),
                .caller = options.caller,
                .candidate = value,
            }),
            .none, .whole => false,
        };
    }

    if (unwrapped.kind() != .field_access) return false;

    const receiver = zig_unwrap_callable(unwrapped.child_first() orelse return false);
    if (receiver.kind() != .identifier_node) return false;

    const member_span = zig_field_access_member(unwrapped) orelse return false;
    const bound = zig_local_mutable_binding(context, receiver) orelse return false;
    const assigned = zig_latest_assignment(context, block, &.{
        .binding = bound,
        .call = options.call,
        .field_name = member_span.text(context.source),
    });

    return zig_push_assigned_field(context, extra, .{
        .assigned = assigned,
        .call_span = options.call.span(),
        .caller = options.caller,
        .member_span = member_span,
    });
}

fn zig_push_assigned_field(
    context: *const Context,
    extra: *ExtraGraph,
    options: struct {
        assigned: ZigLocalAssignment,
        call_span: Span,
        caller: u32,
        member_span: Span,
    },
) bool {
    assert(context.front.language == .zig);
    assert(options.call_span.end() <= context.source.len);

    return switch (options.assigned) {
        .none => false,
        .direct => |value| zig_push_resolved_candidate(context, extra, .{
            .call_span = options.call_span,
            .caller = options.caller,
            .candidate = value,
        }),
        .whole => |value| blk: {
            var list: ZigExprList = .{};

            zig_const_step_apply(context, value, .{ .field = options.member_span }, &list);

            var pushed = false;

            for (list.items[0..list.count]) |candidate| {
                if (zig_push_resolved_candidate(context, extra, .{
                    .call_span = options.call_span,
                    .caller = options.caller,
                    .candidate = candidate,
                })) pushed = true;
            }

            break :blk pushed;
        },
    };
}

fn zig_push_resolved_candidate(
    context: *const Context,
    extra: *ExtraGraph,
    options: struct { call_span: Span, caller: u32, candidate: ZigView },
) bool {
    assert(context.front.language == .zig);
    assert(options.call_span.end() <= context.source.len);

    const resolved = zig_table_resolve_exprs(context, options.candidate);
    var pushed = false;

    for (resolved.items[0..resolved.count]) |item| {
        const target = zig_callee_resolve(context, item) orelse continue;
        extra.push(context, .{
            .call = options.call_span,
            .source = options.caller,
            .target = target,
        });
        pushed = true;
    }

    if (pushed) return true;

    const target = zig_callee_resolve(context, options.candidate) orelse return false;
    extra.push(context, .{ .call = options.call_span, .source = options.caller, .target = target });
    return true;
}

fn zig_enclosing_block(node: ZigView) ?ZigView {
    assert(node.index() < node.tree.count());

    const wrapped: scylla.View = .{ .zig = node };
    var current = wrapped.boundary_above();

    for (0..frame_depth_max) |_| {
        const held = current orelse return null;
        if (held.zig.kind() == .block) return held.zig;
        if (held.zig.kind() == .fn_decl) return null;

        current = held.boundary_above();
    }

    return null;
}

fn zig_local_mutable_binding(context: *const Context, ident: ZigView) ?u32 {
    assert(context.front.language == .zig);
    assert(ident.kind() == .identifier_node);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(ident.span()) orelse return null;
    const bound = bindings.reference_at(reference_index).resolution.bound;
    const binding = bindings.at(bound);
    const declaration = context.view(binding.node).zig;
    if (declaration.kind() != .var_decl) return null;

    const variable = declaration.as_declaration() orelse return null;
    if (!variable.is_mutable()) return null;
    if (declaration.holds(.pub_keyword)) return null;
    if (declaration.holds(.export_keyword)) return null;
    return bound;
}

fn zig_latest_assignment(
    context: *const Context,
    block: ZigView,
    query: *const ZigAssignmentQuery,
) ZigLocalAssignment {
    assert(block.kind() == .block);
    assert(block.index() < query.call.index());

    const statement = zig_statement_in(&.{
        .block = block,
        .node = query.call,
    }) orelse return .none;

    const writes = context.writes().of(query.binding);
    const first = std.sort.partitionPoint(Write, writes, statement.index(), Write.before_node);

    if (statement.span().offset < query.call.span().offset) {
        if (zig_writes_within(context, statement, writes[first..])) return .none;
    }

    for (0..@min(first, write_step_max)) |step| {
        const write = writes[first - 1 - step];
        if (write.node < block.index()) return .none;

        const written = context.view(write.node).zig;
        const earlier = zig_statement_in(&.{ .block = block, .node = written }) orelse return .none;
        const assigned = zig_statement_assignment(context, earlier, query);
        if (assigned != .none) return assigned;

        const assignment = BindingWrites.zig_assignment_of(written) orelse return .none;
        if (assignment.index() != earlier.index()) return .none;
    }

    return .none;
}

fn zig_writes_within(context: *const Context, statement: ZigView, writes: []const Write) bool {
    assert(context.front.language == .zig);
    assert(statement.span().end() <= context.source.len);
    if (writes.len > 0) assert(writes[0].node < context.front.node_count());

    for (writes) |write| {
        const written = context.view(write.node).zig;
        if (!statement.span().contains(written.span().offset)) return false;

        const assignment = BindingWrites.zig_assignment_of(written) orelse return true;
        if (assignment.index() != statement.index()) return true;
    }

    return false;
}

fn zig_statement_assignment(
    context: *const Context,
    statement: ZigView,
    query: *const ZigAssignmentQuery,
) ZigLocalAssignment {
    assert(context.front.language == .zig);
    assert(statement.index() < statement.tree.count());

    if (statement.kind() != .assign) return .none;

    const lhs = zig_unwrap_callable(statement.child_first() orelse return .none);
    const rhs = statement.children().last() orelse return .none;

    const hit = zig_lhs_matches_binding(
        context,
        lhs,
        query.binding,
        query.field_name,
    ) orelse return .none;

    return switch (hit) {
        .direct => .{ .direct = rhs },
        .whole => .{ .whole = rhs },
    };
}

fn zig_statement_in(options: *const struct { block: ZigView, node: ZigView }) ?ZigView {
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

fn zig_lhs_matches_binding(
    context: *const Context,
    lhs: ZigView,
    target_binding: u32,
    field_name: ?[]const u8,
) ?enum { direct, whole } {
    assert(context.front.language == .zig);
    assert(lhs.index() < lhs.tree.count());

    const bindings = context.front.bindings();

    if (lhs.kind() == .identifier_node) {
        const reference = bindings.reference_bound_named(lhs.span()) orelse return null;
        if (bindings.reference_at(reference).resolution.bound != target_binding) return null;
        return if (field_name == null) .direct else .whole;
    }

    const wanted = field_name orelse return null;
    if (lhs.kind() != .field_access) return null;

    const receiver = zig_unwrap_callable(lhs.child_first() orelse return null);
    if (receiver.kind() != .identifier_node) return null;

    const member = zig_field_access_member(lhs) orelse return null;
    if (!std.mem.eql(u8, member.text(context.source), wanted)) return null;

    const reference = bindings.reference_bound_named(receiver.span()) orelse return null;
    if (bindings.reference_at(reference).resolution.bound != target_binding) return null;
    return .direct;
}

fn zig_table_resolve_exprs(context: *const Context, expression: ZigView) ZigExprList {
    assert(context.front.language == .zig);
    assert(expression.span().end() <= context.source.len);

    var steps: [expression_step_max]ZigConstStep = undefined;
    var step_count: u32 = 0;
    var current = expression;
    var hops: u32 = 0;

    for (0..expression_step_max) |_| {
        current = zig_unwrap_callable(current);

        switch (current.kind()) {
            .field_access => {
                if (step_count >= expression_step_max) return .{};

                const member = zig_field_access_member(current) orelse return .{};
                steps[step_count] = .{ .field = member };
                step_count += 1;
                current = current.child_first() orelse return .{};
            },
            .array_access => {
                if (step_count >= expression_step_max) return .{};

                var parts = current.children();
                const base = parts.next() orelse return .{};
                const index_expression = parts.next() orelse return .{};
                steps[step_count] = .{ .index = zig_const_index_of(context, index_expression) };
                step_count += 1;
                current = base;
            },
            .identifier_node => {
                if (hops >= alias_hop_max) break;

                current = zig_const_ident_unwrap(context, current) orelse break;
                hops += 1;
            },
            else => break,
        }
    }

    if (step_count == 0) return .{};

    var list: ZigExprList = .{};
    list.push(current);

    for (0..step_count) |ordinal| {
        var list_next: ZigExprList = .{};

        for (list.items[0..list.count]) |item| {
            zig_const_step_apply(context, item, steps[step_count - 1 - ordinal], &list_next);
        }

        if (list_next.count == 0) return .{};

        list = list_next;
    }

    return list;
}

fn zig_const_step_apply(
    context: *const Context,
    item: ZigView,
    step: ZigConstStep,
    out: *ZigExprList,
) void {
    assert(context.front.language == .zig);
    assert(item.index() < item.tree.count());
    assert(out.count <= zig_table_targets_max);

    assert(switch (step) {
        .field => |member_span| member_span.end() <= context.source.len,
        .index => |maybe_index| maybe_index == null or maybe_index.? < std.math.maxInt(u32),
    });

    var held = item;

    for (0..alias_hop_max + 1) |_| {
        held = zig_unwrap_callable(held);
        if (held.kind() != .identifier_node) break;

        held = zig_const_ident_unwrap(context, held) orelse break;
    }

    switch (step) {
        .field => |member_span| zig_const_field_step_apply(context, held, member_span, out),
        .index => |maybe_index| {
            switch (held.kind()) {
                .array_init, .array_init_dot => {},
                else => return,
            }

            var elements = held.children();
            if (held.kind() == .array_init) _ = elements.next() orelse return;

            for (0..elements.remaining) |ordinal| {
                const element = elements.next() orelse break;

                if (maybe_index) |wanted| {
                    if (ordinal != wanted) continue;

                    out.push(element);

                    return;
                }

                out.push(element);
            }
        },
    }
}

fn zig_const_field_step_apply(
    context: *const Context,
    held: ZigView,
    member_span: Span,
    out: *ZigExprList,
) void {
    assert(context.front.language == .zig);
    assert(member_span.end() <= context.source.len);
    assert(held.span().end() <= context.source.len);

    const name = member_span.text(context.source);

    switch (held.kind()) {
        .struct_init, .struct_init_dot => {
            if (zig_struct_init_field_value(context, held, name)) |value| {
                out.push(value);
            } else if (zig_struct_init_field_default(context, held, name)) |default_value| {
                out.push(default_value);
            } else {}
        },
        .container_decl, .tagged_union => {
            const declaration = zig_container_member(context, held, .var_decl, name) orelse return;
            const variable = declaration.as_declaration() orelse return;
            if (variable.is_mutable()) return;
            if (variable.value()) |value| out.push(value);
        },
        else => {},
    }
}

fn zig_struct_init_field_value(
    context: *const Context,
    init_view: ZigView,
    field_name: []const u8,
) ?ZigView {
    assert(init_view.kind() == .struct_init or init_view.kind() == .struct_init_dot);
    assert(field_name.len > 0);
    assert(init_view.span().end() <= context.source.len);

    const brace = init_view.token_first(.brace_open) orelse return null;
    var positions = init_view.positions();
    var state: u8 = 0;
    var after_equal: ?u32 = null;

    for (0..init_view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        if (position <= brace) continue;

        const kind = init_view.token_kind(position);

        if (state == 0) {
            if (kind == .dot) state = 1;
        } else if (state == 1) {
            const same = kind == .identifier and
                std.mem.eql(u8, init_view.token_at(position).text(context.source), field_name);
            state = if (same) 2 else 0;
        } else {
            if (kind == .equal) {
                after_equal = position;
                break;
            }

            state = 0;
        }
    }

    const equal_position = after_equal orelse return null;
    var children = init_view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > equal_position) return child;
    }

    return null;
}

fn zig_struct_init_field_default(
    context: *const Context,
    init_view: ZigView,
    field_name: []const u8,
) ?ZigView {
    assert(init_view.kind() == .struct_init or init_view.kind() == .struct_init_dot);
    assert(field_name.len > 0);

    const container_node = zig_struct_init_container(context, init_view) orelse return null;
    if (container_node >= context.front.node_count()) return null;

    const container = context.view(container_node).zig;

    return zig_container_field_default_node(context, container, field_name);
}

fn zig_struct_init_container(context: *const Context, init_view: ZigView) ?u32 {
    assert(init_view.kind() == .struct_init or init_view.kind() == .struct_init_dot);
    assert(context.front.language == .zig);

    if (init_view.kind() == .struct_init) {
        const type_expression = init_view.child_first() orelse return null;
        const resolved = zig_type_resolve(context, type_expression) orelse return null;
        if (resolved.index_depth > 0) return null;
        if (resolved.outer_depth > 0) return null;
        if (resolved.std_kind != .none) return null;
        return resolved.container_node;
    }

    var current = init_view;
    var depth: u32 = 0;

    for (0..type_peel_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .grouped_expression, .@"comptime", .address_of => current = parent,
            .var_decl => {
                const variable = parent.as_declaration() orelse return null;
                const type_node = variable.type_of() orelse return null;
                const resolved = zig_type_resolve(context, type_node) orelse return null;
                if (resolved.outer_depth > 0) return null;
                if (resolved.std_kind != .none) return null;
                if (resolved.index_depth != depth) return null;
                return resolved.container_node;
            },
            .container_field => {
                const type_node = zig_field_type_node(parent) orelse return null;
                const resolved = zig_type_resolve(context, type_node) orelse return null;
                if (resolved.outer_depth > 0) return null;
                if (resolved.std_kind != .none) return null;
                if (resolved.index_depth != depth) return null;
                return resolved.container_node;
            },
            .array_init => {
                const array_type = parent.child_first() orelse return null;
                const resolved = zig_type_resolve(context, array_type) orelse return null;
                if (resolved.index_depth == 0) return null;
                if (resolved.outer_depth > 0) return null;
                if (resolved.std_kind != .none) return null;
                if (resolved.index_depth - 1 != depth) return null;
                return resolved.container_node;
            },
            .array_init_dot => {
                depth += 1;
                current = parent;
            },
            .assign => {
                const lhs = parent.child_first() orelse return null;
                const resolved = zig_expression_infer(context, lhs) orelse return null;
                if (resolved.outer_depth > 0) return null;
                if (resolved.std_kind != .none) return null;
                if (resolved.index_depth != depth) return null;
                return resolved.container_node;
            },
            else => return null,
        }
    }

    return null;
}

fn zig_field_type_node(field_view: ZigView) ?ZigView {
    assert(field_view.kind() == .container_field);
    assert(field_view.token_start() <= field_view.token_end());

    const colon = field_view.token_first(.colon) orelse return null;
    const stop = field_view.token_first(.equal) orelse field_view.token_end();
    var children = field_view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() <= colon) continue;
        if (child.token_end() > stop) continue;
        return child;
    }

    return null;
}

fn zig_container_field_default_node(
    context: *const Context,
    container: ZigView,
    name: []const u8,
) ?ZigView {
    assert(name.len <= context.source.len);
    assert(container.span().end() <= context.source.len);

    const field = zig_container_member(context, container, .container_field, name) orelse
        return null;
    const equal = field.token_first(.equal) orelse return null;
    var children = field.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > equal) return child;
    }

    return null;
}

fn zig_const_index_of(context: *const Context, expression: ZigView) ?u32 {
    assert(context.front.language == .zig);
    assert(expression.span().end() <= context.source.len);

    var current = expression;

    for (0..alias_hop_max + 1) |_| {
        current = zig_unwrap_callable(current);

        if (current.kind() == .identifier_node) {
            current = zig_const_ident_unwrap(context, current) orelse return null;

            continue;
        }

        if (current.kind() != .number_literal) return null;

        var buffer: [zig_index_bytes_max]u8 = undefined;
        var length: u32 = 0;

        for (current.text(context.source)) |byte| {
            if (byte == '_') continue;
            if (length == zig_index_bytes_max) return null;

            buffer[length] = byte;
            length += 1;
        }

        if (length == 0) return null;

        const parsed = std.fmt.parseInt(u32, buffer[0..length], 0) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => return null,
        };
        if (parsed == std.math.maxInt(u32)) return null;
        return parsed;
    }

    return null;
}

fn zig_callee_resolve(context: *const Context, expression: ZigView) ?u32 {
    assert(context.front.language == .zig);
    assert(expression.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    var current = expression;

    for (0..alias_hop_max + 1) |_| {
        current = zig_unwrap_callable(current);

        if (current.kind() == .identifier_node) {
            if (zig_const_ident_unwrap(context, current)) |value| {
                current = value;

                continue;
            }

            const reference_index = bindings.reference_bound_named(current.span()) orelse
                return null;
            const binding = bindings.at(bindings.reference_at(reference_index).resolution.bound);
            const declaration = context.view(binding.node).zig;
            if (declaration.kind() != .fn_decl) return null;
            return no_recursion.function_row_of_node(context, declaration.index());
        }

        if (current.kind() != .field_access) return null;

        const receiver = current.child_first() orelse return null;
        const member_span = zig_field_access_member(current) orelse return null;
        const member_name = member_span.text(context.source);
        const receiver_type = zig_expression_infer(context, receiver) orelse return null;
        if (receiver_type.index_depth > 0) return null;
        if (receiver_type.outer_depth > 0) return null;
        if (receiver_type.std_kind != .none) return null;
        if (receiver_type.container_node >= context.front.node_count()) return null;

        const container = context.view(receiver_type.container_node).zig;

        if (zig_container_member(context, container, .fn_decl, member_name)) |fn_node| {
            return no_recursion.function_row_of_node(context, fn_node.index());
        }

        const declaration_node = zig_container_member(
            context,
            container,
            .var_decl,
            member_name,
        ) orelse return null;

        const variable = declaration_node.as_declaration() orelse return null;
        if (variable.is_mutable()) return null;

        current = variable.value() orelse return null;
    }

    return null;
}

fn zig_unwrap_callable(expression: ZigView) ZigView {
    assert(expression.span().length <= std.math.maxInt(u32));

    var current = expression;

    for (0..type_peel_max) |_| {
        switch (current.kind()) {
            .address_of, .@"comptime", .deref, .grouped_expression => {
                current = current.child_first() orelse break;
            },
            else => break,
        }
    }

    assert(current.token_start() <= current.token_end());

    return current;
}

fn zig_expression_infer(context: *const Context, expression: ZigView) ?ZigType {
    assert(context.front.language == .zig);
    assert(expression.span().end() <= context.source.len);

    var steps: [expression_step_max]ZigStep = undefined;
    var counters: StepCounters = .{};
    var current = expression;
    var resolved: ?ZigType = null;

    for (0..expression_step_max) |_| {
        const outcome: ZigExprOutcome = switch (current.kind()) {
            .block, .@"catch", .@"if", .@"orelse", .@"switch" => .{
                .base = zig_branch_expression_infer(context, current) orelse return null,
            },
            .array_init_dot => .{
                .base = zig_tuple_literal_infer(context, current) orelse return null,
            },
            else => zig_expression_step_simple(context, current, &steps, &counters),
        };

        switch (outcome) {
            .base => |found| {
                resolved = found;
                break;
            },
            .failed => return null,
            .next => |next| current = next,
        }
    }

    const start = resolved orelse return null;
    return zig_steps_apply(context, start, &steps, counters.step_count);
}

fn zig_steps_apply(
    context: *const Context,
    start: ZigType,
    steps: *const [expression_step_max]ZigStep,
    step_count: u32,
) ?ZigType {
    assert(context.front.language == .zig);
    assert(start.container_node == zig_container_none or
        start.container_node < context.front.node_count());
    assert(step_count <= expression_step_max);

    var held = start;
    var index = step_count;

    for (0..step_count) |_| {
        index -= 1;
        held = zig_step_apply(context, held, steps[index]) orelse return null;
    }

    return held;
}

fn zig_branch_expression_infer(context: *const Context, root: ZigView) ?ZigType {
    assert(context.front.language == .zig);
    assert(root.index() < context.front.node_count());

    var work: [zig_branch_work_max]ZigView = undefined;
    var count: u32 = 1;
    var index: u32 = 0;
    var expected: ?ZigType = null;

    work[0] = root;

    for (0..zig_branch_work_max) |_| {
        if (index >= count) break;

        const item = work[index];
        index += 1;

        if (zig_branch_expand(context, item, &work, &count)) continue;
        if (zig_is_diverging_expression(item, context.source)) continue;

        const resolved = zig_expression_infer_simple(context, item) orelse continue;

        if (expected) |seen| {
            if (!zig_types_equal(context, &.{ .left = seen, .right = resolved })) return null;
        } else {
            expected = resolved;
        }
    }

    return expected;
}

fn zig_branch_expand(
    context: *const Context,
    item: ZigView,
    work: *[zig_branch_work_max]ZigView,
    count: *u32,
) bool {
    assert(context.front.language == .zig);
    assert(item.index() < context.front.node_count());
    assert(count.* <= zig_branch_work_max);

    switch (item.kind()) {
        .address_of,
        .@"comptime",
        .deref,
        .grouped_expression,
        .@"try",
        .unwrap_optional,
        => {
            if (item.child_first()) |inner| zig_branch_push(work, count, inner);
            return true;
        },
        .@"catch", .@"orelse" => {
            if (item.child_first()) |first| {
                zig_branch_push(work, count, first);

                if (item.children().last()) |last| {
                    if (last.index() != first.index()) zig_branch_push(work, count, last);
                }
            }

            return true;
        },
        .@"if" => {
            const statement = item.as_statement() orelse return true;
            if (statement.body()) |then_arm| zig_branch_push(work, count, then_arm);
            if (statement.else_branch()) |else_arm| zig_branch_push(work, count, else_arm);
            return true;
        },
        .@"switch" => {
            var cases = item.children_of(.switch_case);

            for (0..cases.remaining) |_| {
                const case_view = cases.next() orelse break;
                const arrow = case_view.token_first(.arrow) orelse continue;
                const body = case_view.children().last() orelse continue;
                if (body.token_start() > arrow) zig_branch_push(work, count, body);
            }

            return true;
        },
        .block => {
            const label = zig_label_token(item, context.source) orelse return false;

            zig_block_breaks_push(context, item, label, work, count);

            return true;
        },
        else => return false,
    }
}

fn zig_branch_push(work: *[zig_branch_work_max]ZigView, count: *u32, view: ZigView) void {
    assert(count.* <= zig_branch_work_max);
    assert(view.index() < view.tree.count());

    if (count.* >= zig_branch_work_max) return;

    work[count.*] = view;
    count.* += 1;
}

fn zig_label_token(view: ZigView, source: []const u8) ?[]const u8 {
    assert(view.kind() == .block or view.kind() == .@"break");
    assert(view.span().end() <= source.len);

    var positions = view.positions();
    const first = positions.next() orelse return null;
    const second = positions.next() orelse return null;

    if (view.kind() == .block) {
        if (view.token_kind(first) != .identifier) return null;
        if (view.token_kind(second) != .colon) return null;
        return view.token_at(first).text(source);
    }

    if (view.token_kind(first) != .break_keyword) return null;
    if (view.token_kind(second) != .colon) return null;

    const third = positions.next() orelse return null;
    if (view.token_kind(third) != .identifier) return null;
    return view.token_at(third).text(source);
}

fn zig_block_breaks_push(
    context: *const Context,
    block: ZigView,
    label: []const u8,
    work: *[zig_branch_work_max]ZigView,
    count: *u32,
) void {
    assert(block.kind() == .block);
    assert(label.len > 0);
    assert(count.* <= zig_branch_work_max);

    const end = block.span().end();
    const limit = @min(context.front.node_count(), block.index() + 512);

    for (block.index() + 1..limit) |node_index| {
        const node = context.view(@intCast(node_index)).zig;
        if (node.span().offset >= end) break;
        if (node.kind() != .@"break") continue;

        const target = zig_label_token(node, context.source) orelse continue;
        if (!std.mem.eql(u8, target, label)) continue;

        const value = node.child_first() orelse continue;

        zig_branch_push(work, count, value);
    }
}

fn zig_is_diverging_expression(view: ZigView, source: []const u8) bool {
    assert(view.span().end() <= source.len);
    assert(view.token_start() <= view.token_end());

    switch (view.kind()) {
        .@"break", .@"continue", .error_value, .@"return", .unreachable_literal => return true,
        .identifier_node => return scan.word_in(&zig_diverging_idents, view.text(source)),
        .builtin_call => {
            const position = view.token_first(.builtin) orelse return false;
            return scan.word_in(&zig_diverging_builtins, view.token_at(position).text(source));
        },
        .block => {
            const last = view.children().last() orelse return false;

            return switch (last.kind()) {
                .@"break", .@"continue", .@"return", .unreachable_literal => true,
                else => false,
            };
        },
        else => return false,
    }
}

fn zig_tuple_literal_infer(context: *const Context, tuple_view: ZigView) ?ZigType {
    assert(tuple_view.kind() == .array_init_dot);
    assert(context.front.language == .zig);

    var children = tuple_view.children();
    var expected: ?ZigType = null;

    for (0..@min(children.remaining, zig_branch_work_max)) |_| {
        const element = children.next() orelse break;
        if (zig_is_diverging_expression(element, context.source)) continue;

        const resolved = zig_expression_infer_simple(context, element) orelse continue;
        if (resolved.std_kind != .none) return null;
        if (resolved.outer_depth > 0) return null;

        if (expected) |seen| {
            if (!std.meta.eql(seen, resolved)) return null;
        } else {
            expected = resolved;
        }
    }

    var result = expected orelse return null;
    result.index_depth +|= 1;

    return result;
}

fn zig_expression_infer_simple(context: *const Context, expression: ZigView) ?ZigType {
    assert(context.front.language == .zig);
    assert(expression.span().end() <= context.source.len);

    var steps: [expression_step_max]ZigStep = undefined;
    var counters: StepCounters = .{};
    var current = expression;
    var resolved: ?ZigType = null;

    for (0..expression_step_max) |_| {
        const outcome = zig_expression_step_simple(context, current, &steps, &counters);

        switch (outcome) {
            .base => |found| {
                resolved = found;
                break;
            },
            .failed => return null,
            .next => |next| current = next,
        }
    }

    const start = resolved orelse return null;
    return zig_steps_apply(context, start, &steps, counters.step_count);
}

fn zig_expression_step_simple(
    context: *const Context,
    current: ZigView,
    steps: *[expression_step_max]ZigStep,
    counters: *StepCounters,
) ZigExprOutcome {
    assert(context.front.language == .zig);
    assert(current.index() < context.front.node_count());
    assert(counters.step_count <= expression_step_max);
    assert(counters.hop_count <= alias_hop_max);

    switch (current.kind()) {
        .address_of,
        .@"catch",
        .@"comptime",
        .deref,
        .grouped_expression,
        .@"orelse",
        .slice,
        .@"try",
        .unwrap_optional,
        => return .{ .next = current.child_first() orelse return .failed },
        .array_access => {
            if (counters.step_count >= expression_step_max) return .failed;

            steps[counters.step_count] = .element;
            counters.step_count += 1;

            return .{ .next = current.child_first() orelse return .failed };
        },
        .field_access => {
            if (counters.step_count >= expression_step_max) return .failed;

            const member = zig_field_access_member(current) orelse return .failed;

            steps[counters.step_count] = .{ .field = member };
            counters.step_count += 1;

            return .{ .next = current.child_first() orelse return .failed };
        },
        .builtin_call => return zig_expression_builtin_step(context, current),
        .container_decl, .tagged_union => {
            return .{ .base = .{ .container_node = current.index() } };
        },
        .array_init, .struct_init => {
            const type_expression = current.child_first() orelse return .failed;
            const found = zig_type_resolve(context, type_expression) orelse return .failed;
            return .{ .base = found };
        },
        .call => return zig_expression_call_step(context, current, steps, &counters.step_count),
        .identifier_node => return zig_expression_ident_step(context, current, steps, counters),
        else => return .failed,
    }
}

fn zig_expression_builtin_step(context: *const Context, current: ZigView) ZigExprOutcome {
    assert(current.kind() == .builtin_call);
    assert(context.front.language == .zig);

    const name_position = current.token_first(.builtin) orelse return .failed;
    const name = current.token_at(name_position).text(context.source);

    if (std.mem.eql(u8, name, "@This")) {
        return .{ .base = .{ .container_node = zig_enclosing_container(current) } };
    }

    const call = current.as_call() orelse return .failed;
    var arguments = call.arguments();
    const first = arguments.next() orelse return .failed;

    if (std.mem.eql(u8, name, "@as")) {
        const resolved = zig_type_resolve(context, first) orelse return .failed;
        return .{ .base = resolved };
    }

    if (scan.word_in(&zig_cast_builtins, name)) return .{ .next = first };

    return .failed;
}

fn zig_expression_call_step(
    context: *const Context,
    call_view: ZigView,
    steps: *[expression_step_max]ZigStep,
    step_count: *u32,
) ZigExprOutcome {
    assert(call_view.kind() == .call);
    assert(step_count.* <= expression_step_max);

    const call = call_view.as_call() orelse return .failed;
    const callee = call.callee() orelse return .failed;

    if (zig_std_callee_classify(context, callee) != .none) {
        if (zig_type_resolve(context, call_view)) |std_type| {
            return .{ .base = std_type };
        }
    }

    if (callee.kind() == .field_access) {
        const member = zig_field_access_member(callee) orelse return .failed;
        const receiver = callee.child_first() orelse return .failed;

        if (zig_allocator_call_type(
            context,
            call,
            receiver,
            member.text(context.source),
        )) |allocated| {
            return .{ .base = allocated };
        }

        if (step_count.* >= expression_step_max) return .failed;

        steps[step_count.*] = .{ .method_call = member };
        step_count.* += 1;

        return .{ .next = receiver };
    }

    if (callee.kind() != .identifier_node) return .failed;

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(callee.span()) orelse return .failed;
    const binding = bindings.at(bindings.reference_at(reference_index).resolution.bound);
    const fn_declaration = context.view(binding.node).zig;
    if (fn_declaration.kind() != .fn_decl) return .failed;

    const function = fn_declaration.as_function() orelse return .failed;
    const returns = function.returns() orelse return .failed;

    if (std.mem.eql(u8, scan.trim_ascii(returns.text(context.source)), type_word)) {
        const returned = zig_function_return_expression(fn_declaration) orelse return .failed;
        const resolved = zig_type_resolve(context, returned) orelse return .failed;
        return .{ .base = resolved };
    }

    const resolved = zig_type_resolve(context, returns) orelse return .failed;
    return .{ .base = resolved };
}

fn zig_allocator_call_type(
    context: *const Context,
    call: scylla.zig.Call,
    receiver: ZigView,
    member_name: []const u8,
) ?ZigType {
    assert(context.front.language == .zig);
    assert(call.view.index() < call.view.tree.count());
    assert(member_name.len <= context.source.len);

    const is_create = std.mem.eql(u8, member_name, "create");

    if (!is_create) {
        if (!scan.word_in(&zig_allocation_slice_calls, member_name)) return null;
    }

    if (zig_container_of_head(context, receiver) != null) return null;

    var arguments = call.arguments();
    const type_argument = arguments.next() orelse return null;

    if (is_create) {
        if (arguments.next() != null) return null;
        return zig_type_resolve(context, type_argument);
    }

    _ = arguments.next() orelse return null;

    const resolved = zig_type_resolve(context, type_argument) orelse return null;

    return resolved.in_a_slice(1);
}

fn zig_expression_ident_step(
    context: *const Context,
    ident_view: ZigView,
    steps: *[expression_step_max]ZigStep,
    counters: *StepCounters,
) ZigExprOutcome {
    assert(ident_view.kind() == .identifier_node);
    assert(counters.step_count <= expression_step_max);
    assert(counters.hop_count <= alias_hop_max);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(ident_view.span()) orelse return .failed;
    const binding = bindings.at(bindings.reference_at(reference_index).resolution.bound);
    const declaration = context.view(binding.node).zig;

    switch (declaration.kind()) {
        .fn_proto => {
            const fn_node = declaration.parent() orelse return .failed;
            if (fn_node.kind() != .fn_decl) return .failed;

            const function = context.view(fn_node.index()).as_function() orelse return .failed;
            var parameters = function.parameters();

            for (0..parameter_count_max) |_| {
                const parameter = parameters.next() orelse break;
                const name_position = parameter.name orelse continue;
                if (context.front_token(name_position).offset != binding.name.offset) continue;

                const type_view = parameter.type_of orelse return .failed;
                const resolved = zig_type_resolve(context, type_view.zig) orelse return .failed;
                return .{ .base = resolved };
            }

            return .failed;
        },
        .var_decl => {
            const variable = declaration.as_declaration() orelse return .failed;

            if (variable.type_of()) |type_node| {
                const resolved = zig_type_resolve(context, type_node) orelse return .failed;
                return .{ .base = resolved };
            }

            if (counters.hop_count >= alias_hop_max) return .failed;

            counters.hop_count += 1;

            const value = variable.value() orelse
                zig_destructure_value(declaration) orelse return .failed;

            return .{ .next = value };
        },
        .@"for", .@"if", .switch_case, .@"while" => {
            return zig_expression_capture_step(declaration, binding.name, steps, counters);
        },
        else => return .failed,
    }
}

fn zig_destructure_value(declaration: ZigView) ?ZigView {
    assert(declaration.kind() == .var_decl);
    assert(declaration.index() < declaration.tree.count());

    const parent = declaration.parent() orelse return null;
    if (parent.kind() != .assign_destructure) return null;

    var children = parent.children();
    var ordinal: u32 = std.math.maxInt(u32);
    var total: u32 = 0;
    var rhs: ?ZigView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.index() == declaration.index()) ordinal = total;

        rhs = child;
        total += 1;
    }

    if (total < 2) return null;
    if (ordinal >= total - 1) return null;

    var value = rhs orelse return null;

    for (0..type_peel_max) |_| {
        if (value.kind() != .grouped_expression) break;

        value = value.child_first() orelse return null;
    }

    var elements = value.children();

    switch (value.kind()) {
        .array_init_dot => {},
        .array_init => _ = elements.next() orelse return null,
        else => return null,
    }

    for (0..elements.remaining) |index| {
        const element = elements.next() orelse break;
        if (index == ordinal) return element;
    }

    return null;
}

fn zig_expression_capture_step(
    node: ZigView,
    name: Span,
    steps: *[expression_step_max]ZigStep,
    counters: *StepCounters,
) ZigExprOutcome {
    assert(node.index() < node.tree.count());
    assert(name.length > 0);
    assert(counters.step_count <= expression_step_max);
    assert(counters.hop_count <= alias_hop_max);

    if (counters.hop_count >= alias_hop_max) return .failed;

    switch (node.kind()) {
        .@"if", .@"while" => {
            const stop = node.token_first(.else_keyword);

            if (stop) |limit| {
                if (name.offset > node.token_at(limit).offset) return .failed;
            }

            const found = zig_pipe_capture_ordinal(node, name, .{ .start = 0, .stop = stop }) orelse
                return .failed;
            if (found.ordinal != 0) return .failed;

            counters.hop_count += 1;

            const condition = node.child_first() orelse return .failed;
            return .{ .next = condition };
        },
        .@"for" => {
            if (counters.step_count >= expression_step_max) return .failed;

            const found = zig_pipe_capture_ordinal(node, name, .{ .start = 0, .stop = null }) orelse
                return .failed;
            var children = node.children();

            for (0..children.remaining) |index| {
                const child = children.next() orelse break;
                if (child.token_end() > found.bar) break;
                if (index != found.ordinal) continue;

                counters.hop_count += 1;
                steps[counters.step_count] = .element;
                counters.step_count += 1;

                return .{ .next = child };
            }

            return .failed;
        },
        .switch_case => {
            const capture = zig_switch_capture_information(node, name) orelse return .failed;

            if (!capture.is_else) {
                if (counters.step_count >= expression_step_max) return .failed;

                steps[counters.step_count] = .{ .switch_case = node.index() };
                counters.step_count += 1;
            }

            counters.hop_count += 1;

            return .{ .next = capture.scrutinee };
        },
        else => return .failed,
    }
}

fn zig_step_apply(context: *const Context, current: ZigType, step: ZigStep) ?ZigType {
    assert(context.front.language == .zig);
    assert(current.container_node == zig_container_none or
        current.container_node < context.front.node_count());

    assert(switch (step) {
        .element => true,
        .field, .method_call => |span| span.end() <= context.source.len,
        .switch_case => |case_node| case_node < context.front.node_count(),
    });

    if (current.outer_depth > 0) {
        if (step != .element) return null;

        var next = current;
        next.outer_depth -= 1;
        return next;
    }

    switch (current.std_kind) {
        .none => {},
        .list, .segmented_list => return zig_std_list_step(context, current, step),
        .map => return zig_std_map_step(context, current, step),
        .entry_iterator, .map_entry, .value_iterator => {
            return zig_std_iterator_step(context, current, step);
        },
    }

    if (current.container_node >= context.front.node_count()) return null;

    if (step == .element) {
        if (current.index_depth == 0) return null;
        return ZigType.plain(current.container_node, current.index_depth - 1);
    }

    if (current.index_depth > 0) return null;

    return zig_step_apply_container(context, current.container_node, step);
}

fn zig_step_apply_container(
    context: *const Context,
    container_node: u32,
    step: ZigStep,
) ?ZigType {
    assert(context.front.language == .zig);
    assert(container_node < context.front.node_count());
    assert(step != .element);

    const container = context.view(container_node).zig;

    switch (step) {
        .element => unreachable,
        .field => |span| {
            const name = span.text(context.source);

            if (zig_container_member(context, container, .container_field, name)) |field| {
                if (zig_field_type_node(field)) |type_node| {
                    return zig_type_resolve(context, type_node);
                }
            }

            const declaration_node = zig_container_member(
                context,
                container,
                .var_decl,
                name,
            ) orelse return null;

            const variable = declaration_node.as_declaration() orelse return null;

            if (variable.type_of()) |type_node| return zig_type_resolve(context, type_node);

            const value = variable.value() orelse return null;
            return zig_const_value_type(context, value);
        },
        .method_call => |span| {
            const name = span.text(context.source);
            const fn_node = zig_container_member(context, container, .fn_decl, name) orelse
                return null;

            const function = fn_node.as_function() orelse return null;
            const returns = function.returns() orelse return null;

            if (std.mem.eql(u8, scan.trim_ascii(returns.text(context.source)), type_word)) {
                const returned = zig_function_return_expression(fn_node) orelse return null;
                return zig_type_resolve(context, returned);
            }

            return zig_type_resolve(context, returns);
        },
        .switch_case => |case_node| return zig_switch_case_type(
            context,
            .{ .case_node = case_node, .union_node = container_node },
        ),
    }
}

fn zig_const_value_type(context: *const Context, value: ZigView) ?ZigType {
    assert(context.front.language == .zig);
    assert(value.span().end() <= context.source.len);

    var current = value;

    for (0..type_peel_max) |_| {
        switch (current.kind()) {
            .address_of,
            .@"comptime",
            .deref,
            .grouped_expression,
            .@"try",
            .unwrap_optional,
            => current = current.child_first() orelse return null,
            .array_init, .struct_init => {
                const type_expression = current.child_first() orelse return null;
                return zig_type_resolve(context, type_expression);
            },
            .builtin_call => {
                const position = current.token_first(.builtin) orelse return null;
                if (!std.mem.eql(u8, current.token_at(position).text(context.source), "@as")) break;

                const call = current.as_call() orelse return null;
                var arguments = call.arguments();
                const type_argument = arguments.next() orelse return null;
                return zig_type_resolve(context, type_argument);
            },
            else => break,
        }
    }

    return zig_type_resolve(context, current);
}

fn zig_std_list_step(context: *const Context, current: ZigType, step: ZigStep) ?ZigType {
    assert(current.std_kind == .list or current.std_kind == .segmented_list);
    assert(context.front.language == .zig);
    assert(step != .switch_case or step.switch_case < context.front.node_count());

    if (current.container_node >= context.front.node_count()) return null;

    const element = zig_type_at(context, current.container_node) orelse return null;
    const slice = element.in_a_slice(1);

    switch (step) {
        .field => |span| {
            const name = span.text(context.source);
            if (std.mem.eql(u8, name, "empty")) return current;

            if (current.std_kind == .list) {
                if (std.mem.eql(u8, name, "items")) return slice;
            }

            return null;
        },
        .method_call => |span| {
            const name = span.text(context.source);
            if (scan.word_in(&zig_std_list_self_calls, name)) return current;

            if (current.std_kind == .segmented_list) {
                if (scan.word_in(&zig_std_segment_element_calls, name)) return element;

                if (scan.word_in(&zig_std_segment_iterator_calls, name)) {
                    return ZigType.iterator(current.container_node);
                }

                return null;
            }

            if (scan.word_in(&zig_std_list_slice_calls, name)) return slice;
            if (scan.word_in(&zig_std_list_element_calls, name)) return element;
            return null;
        },
        else => return null,
    }
}

fn zig_std_map_step(context: *const Context, current: ZigType, step: ZigStep) ?ZigType {
    assert(current.std_kind == .map);
    assert(context.front.language == .zig);
    assert(step != .switch_case or step.switch_case < context.front.node_count());

    if (step == .field) {
        return if (std.mem.eql(u8, step.field.text(context.source), "empty")) current else null;
    }

    if (step != .method_call) return null;

    const name = step.method_call.text(context.source);
    if (scan.word_in(&zig_std_map_self_calls, name)) return current;

    if (scan.word_in(&zig_std_map_get_calls, name)) {
        return zig_type_at(context, current.container_node);
    }

    if (scan.word_in(&zig_std_map_slice_calls, name)) {
        const node = if (name[0] == 'v') current.container_node else current.key_node;
        const element = zig_type_at(context, node) orelse return null;
        return element.in_a_slice(1);
    }

    if (scan.word_in(&zig_std_map_iterator_calls, name)) {
        const node = if (name[0] == 'v') current.container_node else current.key_node;
        const count = context.front.node_count();
        if (node >= count) return null;
        return ZigType.iterator(node);
    }

    var next = current;

    if (std.mem.eql(u8, name, "iterator")) {
        next.std_kind = .entry_iterator;

        return next;
    }

    if (scan.word_in(&zig_std_map_entry_calls, name)) {
        next.std_kind = .map_entry;

        return next;
    }

    return null;
}

fn zig_std_iterator_step(context: *const Context, current: ZigType, step: ZigStep) ?ZigType {
    assert(context.front.language == .zig);
    assert(current.std_kind != .none);
    assert(step != .switch_case or step.switch_case < context.front.node_count());

    if (current.std_kind == .map_entry) {
        if (step != .field) return null;

        const name = step.field.text(context.source);
        if (scan.word_in(&zig_std_entry_value_fields, name)) {
            return zig_type_at(context, current.container_node);
        }

        if (scan.word_in(&zig_std_entry_key_fields, name)) {
            return zig_type_at(context, current.key_node);
        }

        return null;
    }

    if (step != .method_call) return null;
    if (!std.mem.eql(u8, step.method_call.text(context.source), "next")) return null;

    if (current.std_kind == .entry_iterator) {
        var entry = current;
        entry.std_kind = .map_entry;
        return entry;
    }

    return zig_type_at(context, current.container_node);
}

fn zig_switch_case_type(
    context: *const Context,
    options: struct { case_node: u32, union_node: u32 },
) ?ZigType {
    assert(options.union_node < context.front.node_count());
    assert(options.case_node < context.front.node_count());

    const union_view = context.view(options.union_node).zig;

    switch (union_view.kind()) {
        .tagged_union => {},
        .container_decl => if (!union_view.holds(.union_keyword)) return null,
        else => return null,
    }

    const case_view = context.view(options.case_node).zig;
    const arrow = case_view.token_first(.arrow) orelse return null;
    var children = case_view.children();
    var expected: ?ZigType = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_end() > arrow) break;
        if (child.kind() != .enum_literal) return null;

        const ident = child.token_first(.identifier) orelse return null;
        const field_name = child.token_at(ident).text(context.source);
        const field = zig_container_member(
            context,
            union_view,
            .container_field,
            field_name,
        ) orelse return null;

        const type_node = zig_field_type_node(field) orelse return null;
        const resolved = zig_type_resolve(context, type_node) orelse return null;

        if (expected) |seen| {
            if (!zig_types_equal(context, &.{ .left = seen, .right = resolved })) return null;
        } else {
            expected = resolved;
        }
    }

    return expected;
}

fn zig_type_at(context: *const Context, node: u32) ?ZigType {
    assert(context.front.language == .zig);
    assert(node <= zig_container_none);

    if (node >= context.front.node_count()) return null;
    return zig_type_resolve(context, context.view(node).zig);
}

fn zig_types_equal(
    context: *const Context,
    pair: *const struct { left: ZigType, right: ZigType },
) bool {
    assert(context.front.language == .zig);
    assert(pair.left.container_node <= zig_container_none);

    if (std.meta.eql(pair.left, pair.right)) return true;
    if (pair.left.std_kind == .none) return false;
    if (pair.left.std_kind != pair.right.std_kind) return false;
    if (pair.left.outer_depth != pair.right.outer_depth) return false;

    return zig_nodes_equal(context, .{
        .left = pair.left.container_node,
        .right = pair.right.container_node,
    }) and
        zig_nodes_equal(context, .{ .left = pair.left.key_node, .right = pair.right.key_node });
}

fn zig_nodes_equal(context: *const Context, pair: struct { left: u32, right: u32 }) bool {
    assert(pair.left <= zig_container_none);
    assert(pair.right <= zig_container_none);

    if (pair.left == pair.right) return true;

    const count = context.front.node_count();
    if (pair.left >= count) return false;
    if (pair.right >= count) return false;

    const left_text = context.view(pair.left).zig.text(context.source);
    return std.mem.eql(u8, left_text, context.view(pair.right).zig.text(context.source));
}

fn zig_type_resolve(context: *const Context, type_node: ZigView) ?ZigType {
    assert(context.front.language == .zig);
    assert(type_node.span().end() <= context.source.len);

    var current = type_node;
    var depth: u8 = 0;

    for (0..type_peel_max * 2) |_| {
        switch (current.kind()) {
            .grouped_expression, .optional_type => {
                current = current.child_first() orelse return null;
            },
            .ptr_type => {
                if (current.holds(.bracket_open)) depth +|= 1;

                current = current.children().last() orelse return null;
            },
            .array_type => {
                depth +|= 1;
                current = current.children().last() orelse return null;
            },
            .error_union => current = current.children().last() orelse return null,
            .container_decl, .tagged_union => return ZigType.plain(current.index(), depth),
            .builtin_call => {
                if (!zig_is_this_builtin(current, context.source)) return null;
                return ZigType.plain(zig_enclosing_container(current), depth);
            },
            .identifier_node => current = zig_const_ident_unwrap(context, current) orelse
                return null,
            .field_access => current = zig_type_field_declaration(context, current) orelse
                return null,
            .call => {
                if (zig_std_container_resolve(context, current)) |found| {
                    return found.in_a_slice(depth);
                }

                current = zig_type_call_return(context, current) orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn zig_const_ident_unwrap(context: *const Context, ident: ZigView) ?ZigView {
    assert(context.front.language == .zig);
    assert(ident.kind() == .identifier_node);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(ident.span()) orelse return null;
    const bound = bindings.reference_at(reference_index).resolution.bound;
    const binding = bindings.at(bound);
    const declaration = context.view(binding.node).zig;
    if (declaration.kind() != .var_decl) return null;

    const variable = declaration.as_declaration() orelse return null;

    if (variable.is_mutable()) {
        if (declaration.holds(.pub_keyword)) return null;
        if (declaration.holds(.export_keyword)) return null;
        if (declaration.holds(.extern_keyword)) return null;
        if (zig_binding_is_mutated(context, bound)) return null;
    }

    return variable.value();
}

fn zig_binding_is_mutated(context: *const Context, target_binding: u32) bool {
    assert(context.front.language == .zig);
    assert(target_binding < context.front.bindings().count());

    return context.writes().of(target_binding).len > 0;
}

fn zig_std_container_resolve(context: *const Context, call_view: ZigView) ?ZigType {
    assert(call_view.kind() == .call);
    assert(context.front.language == .zig);

    const call = call_view.as_call() orelse return null;
    const callee = call.callee() orelse return null;
    const kind = zig_std_callee_classify(context, callee);
    if (kind == .none) return null;

    var arguments = call.arguments();
    const first = arguments.next() orelse return null;

    return switch (kind) {
        .list => .{ .container_node = first.index(), .std_kind = .list },
        .map_kv => .{
            .container_node = (arguments.next() orelse return null).index(),
            .key_node = first.index(),
            .std_kind = .map,
        },
        .map_string => .{ .container_node = first.index(), .std_kind = .map },
        .none => unreachable,
        .segmented_list => .{ .container_node = first.index(), .std_kind = .segmented_list },
    };
}

fn zig_std_callee_classify(context: *const Context, callee: ZigView) ZigStdCallee {
    assert(context.front.language == .zig);
    assert(callee.span().end() <= context.source.len);

    var current = callee;

    for (0..alias_hop_max) |_| {
        if (current.kind() == .grouped_expression) {
            current = current.child_first() orelse return .none;

            continue;
        }

        if (current.kind() != .identifier_node) break;

        current = zig_const_ident_unwrap(context, current) orelse break;
    }

    if (current.kind() != .field_access) return .none;

    const member_span = zig_field_access_member(current) orelse return .none;
    const member = member_span.text(context.source);

    if (scan.word_in(&zig_std_list_names, member)) return .list;
    if (std.mem.eql(u8, member, "SegmentedList")) return .segmented_list;
    if (scan.word_in(&zig_std_map_kv_names, member)) return .map_kv;
    if (scan.word_in(&zig_std_map_string_names, member)) return .map_string;
    if (!scan.word_in(&zig_std_array_list_members, member)) return .none;

    var prefix = current.child_first() orelse return .none;

    for (0..alias_hop_max) |_| {
        if (prefix.kind() != .identifier_node) break;
        if (std.mem.eql(u8, prefix.text(context.source), "array_list")) return .list;

        prefix = zig_const_ident_unwrap(context, prefix) orelse return .none;
    }

    if (prefix.kind() != .field_access) return .none;

    const parent_span = zig_field_access_member(prefix) orelse return .none;

    return if (std.mem.eql(u8, parent_span.text(context.source), "array_list")) .list else .none;
}

fn zig_type_field_declaration(context: *const Context, field_access: ZigView) ?ZigView {
    assert(field_access.kind() == .field_access);
    assert(context.front.language == .zig);

    var segments: [alias_hop_max]Span = undefined;
    var segment_count: u32 = 0;
    var current = field_access;

    for (0..alias_hop_max) |_| {
        if (current.kind() != .field_access) break;

        segments[segment_count] = zig_field_access_member(current) orelse return null;
        segment_count += 1;
        current = current.child_first() orelse return null;
    }

    if (segment_count == 0) return null;
    if (current.kind() == .field_access) return null;

    var container_node = zig_container_of_head(context, current) orelse return null;
    var index = segment_count;

    for (0..segment_count) |_| {
        index -= 1;

        const container = context.view(container_node).zig;
        const declaration_node = zig_container_member(
            context,
            container,
            .var_decl,
            segments[index].text(context.source),
        ) orelse return null;

        const variable = declaration_node.as_declaration() orelse return null;
        if (variable.is_mutable()) return null;

        const value = variable.value() orelse return null;
        if (index == 0) return value;

        container_node = zig_container_of_value(value, context.source) orelse return null;
    }

    return null;
}

fn zig_container_of_head(context: *const Context, head: ZigView) ?u32 {
    assert(context.front.language == .zig);
    assert(head.span().end() <= context.source.len);

    if (zig_is_this_builtin(head, context.source)) return zig_enclosing_container(head);
    if (head.kind() != .identifier_node) return null;

    const value = zig_const_ident_unwrap(context, head) orelse return null;
    return zig_container_of_value(value, context.source);
}

fn zig_container_of_value(value: ZigView, source: []const u8) ?u32 {
    assert(value.span().end() <= source.len);
    assert(value.token_start() <= value.token_end());

    switch (value.kind()) {
        .container_decl, .tagged_union => return value.index(),
        else => {},
    }
    if (zig_is_this_builtin(value, source)) return zig_enclosing_container(value);
    return null;
}

fn zig_type_call_return(context: *const Context, call_view: ZigView) ?ZigView {
    assert(call_view.kind() == .call);
    assert(context.front.language == .zig);

    const call = call_view.as_call() orelse return null;
    const callee = call.callee() orelse return null;

    const fn_declaration: ZigView = switch (callee.kind()) {
        .identifier_node => blk: {
            const bindings = context.front.bindings();
            const reference_index = bindings.reference_bound_named(callee.span()) orelse
                return null;
            const binding = bindings.at(bindings.reference_at(reference_index).resolution.bound);
            const found = context.view(binding.node).zig;
            if (found.kind() != .fn_decl) return null;
            break :blk found;
        },
        .field_access => blk: {
            const receiver = callee.child_first() orelse return null;
            const member = zig_field_access_member(callee) orelse return null;
            const container_node = zig_container_of_head(context, receiver) orelse return null;
            const container = context.view(container_node).zig;

            break :blk zig_container_member(
                context,
                container,
                .fn_decl,
                member.text(context.source),
            ) orelse return null;
        },
        else => return null,
    };

    return zig_function_return_expression(fn_declaration);
}

fn zig_function_return_expression(fn_declaration: ZigView) ?ZigView {
    assert(fn_declaration.kind() == .fn_decl);
    assert(fn_declaration.token_start() <= fn_declaration.token_end());

    const body = fn_declaration.child_first_of(.block) orelse return null;
    var children = body.children();
    var single_return: ?ZigView = null;
    var return_count: u32 = 0;

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;
        if (statement.kind() != .@"return") continue;

        const value = statement.child_first() orelse continue;
        switch (value.kind()) {
            .container_decl, .tagged_union => return value,
            else => {},
        }

        single_return = value;
        return_count += 1;
    }

    return if (return_count == 1) single_return else null;
}

fn zig_pipe_capture_ordinal(
    view: ZigView,
    capture_name: Span,
    options: struct { start: u32, stop: ?u32 },
) ?struct { bar: u32, ordinal: u32 } {
    assert(view.index() < view.tree.count());
    assert(capture_name.length > 0);
    assert(options.start <= view.token_end());
    assert(options.stop == null or options.stop.? <= view.token_end());

    var positions = view.positions();
    var in_pipe = false;
    var bar: u32 = 0;
    var ordinal: u32 = 0;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (position < options.start) continue;

        if (options.stop) |limit| {
            if (position >= limit) break;
        }

        switch (view.token_kind(position)) {
            .pipe => {
                if (in_pipe) break;

                in_pipe = true;
                bar = position;
            },
            .comma => if (in_pipe) {
                ordinal += 1;
            },
            .identifier => if (in_pipe) {
                if (view.token_at(position).offset == capture_name.offset) {
                    return .{ .bar = bar, .ordinal = ordinal };
                }
            },
            else => {},
        }
    }

    return null;
}

fn zig_switch_capture_information(case_view: ZigView, capture_name: Span) ?ZigSwitchCapture {
    assert(case_view.kind() == .switch_case);
    assert(capture_name.length > 0);

    const arrow = case_view.token_first(.arrow) orelse return null;
    var positions = case_view.positions();
    var has_else = false;
    var has_inline = false;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (position >= arrow) break;

        const token_kind = case_view.token_kind(position);
        if (token_kind == .else_keyword) has_else = true;
        if (token_kind == .inline_keyword) has_inline = true;
    }

    if (has_else) {
        if (has_inline) return null;
    }

    const found = zig_pipe_capture_ordinal(
        case_view,
        capture_name,
        .{ .start = arrow + 1, .stop = null },
    ) orelse return null;
    if (found.ordinal != 0) return null;

    const switch_view = case_view.parent() orelse return null;
    if (switch_view.kind() != .@"switch") return null;

    const scrutinee = switch_view.child_first() orelse return null;
    return .{ .is_else = has_else, .scrutinee = scrutinee };
}

fn zig_is_this_builtin(view: ZigView, source: []const u8) bool {
    assert(view.span().end() <= source.len);
    assert(view.token_start() <= view.token_end());

    if (view.kind() != .builtin_call) return false;

    const name_position = view.token_first(.builtin) orelse return false;

    return std.mem.eql(u8, view.token_at(name_position).text(source), "@This");
}

fn zig_enclosing_container(view: ZigView) u32 {
    assert(view.token_start() <= view.token_end());
    assert(view.span().length <= std.math.maxInt(u32));

    var current = view.parent();

    for (0..frame_depth_max) |_| {
        const held = current orelse return 0;

        switch (held.kind()) {
            .container_decl, .root, .tagged_union => return held.index(),
            else => current = held.parent(),
        }
    }

    return 0;
}

fn zig_container_member(
    context: *const Context,
    container: ZigView,
    kind: ZigKind,
    name: []const u8,
) ?ZigView {
    assert(kind == .container_field or kind == .fn_decl or kind == .var_decl);
    assert(container.span().end() <= context.source.len);

    if (name.len == 0) return null;

    const scope = context.view(container.index());

    return switch (member_index.member_named(context.front, scope, name)) {
        .absent, .unindexed => null,
        .node => |node| if (node.zig.kind() == kind) node.zig else null,
    };
}

fn zig_field_access_member(field_access: ZigView) ?Span {
    assert(field_access.kind() == .field_access);
    assert(field_access.token_start() <= field_access.token_end());

    const position = field_access.positions_of(.identifier).last() orelse return null;

    return field_access.token_at(position).span();
}

test "zig function pointer field taking its struct default reports" {
    const defaulted =
        \\const Defaulted = struct {
        \\    run: *const fn (u32) void = by_default,
        \\};
        \\
        \\fn by_default(n: u32) void {
        \\    if (n == 0) return;
        \\    const held: Defaulted = .{};
        \\    held.run(n - 1);
        \\}
        \\
    ;

    const named_init =
        \\const Defaulted = struct {
        \\    run: *const fn (u32) void = &by_default,
        \\};
        \\
        \\fn by_default(n: u32) void {
        \\    if (n == 0) return;
        \\    const held = Defaulted{};
        \\    held.run(n - 1);
        \\}
        \\
    ;

    const overridden =
        \\const Defaulted = struct {
        \\    run: *const fn (u32) void = by_default,
        \\};
        \\
        \\fn other(n: u32) void {
        \\    _ = n;
        \\}
        \\
        \\fn by_default(n: u32) void {
        \\    if (n == 0) return;
        \\    const held: Defaulted = .{ .run = other };
        \\    held.run(n - 1);
        \\}
        \\
    ;

    var found_defaulted = try testing.analyze(no_recursion, .zig, defaulted);
    defer found_defaulted.deinit();

    var found_named = try testing.analyze(no_recursion, .zig, named_init);
    defer found_named.deinit();

    try std.testing.expectEqual(@as(u32, 1), found_defaulted.count());
    try std.testing.expectEqual(@as(u32, 1), found_named.count());
    try testing.expect_quiet(no_recursion, .zig, overridden);
}

test "zig unmodified private var table and same-block field assignment report" {
    const unmodified_variable =
        \\const Handler = struct {
        \\    run: *const fn (u32) void,
        \\};
        \\var by_var: Handler = .{ .run = walk_var };
        \\
        \\fn walk_var(n: u32) void {
        \\    if (n == 0) return;
        \\    by_var.run(n - 1);
        \\}
        \\
    ;

    const assigned_field =
        \\const Handler = struct {
        \\    run: *const fn (u32) void,
        \\};
        \\
        \\fn by_assigned(n: u32) void {
        \\    if (n == 0) return;
        \\    var handler: Handler = undefined;
        \\    handler.run = by_assigned;
        \\    handler.run(n - 1);
        \\}
        \\
    ;

    const assigned_variable =
        \\fn by_var_fn(n: u32) void {
        \\    if (n == 0) return;
        \\    var step: *const fn (u32) void = undefined;
        \\    step = by_var_fn;
        \\    step(n - 1);
        \\}
        \\
    ;

    const overwritten =
        \\const Handler = struct {
        \\    run: *const fn (u32) void,
        \\};
        \\pub var exported: Handler = .{ .run = walk_pub };
        \\
        \\fn stop(n: u32) void {
        \\    _ = n;
        \\}
        \\
        \\fn walk_pub(n: u32) void {
        \\    if (n == 0) return;
        \\    exported.run(n - 1);
        \\}
        \\
        \\fn walk_replaced(n: u32) void {
        \\    if (n == 0) return;
        \\    var handler: Handler = undefined;
        \\    handler.run = walk_replaced;
        \\    handler.run = stop;
        \\    handler.run(n - 1);
        \\}
        \\
    ;

    var found_variable = try testing.analyze(no_recursion, .zig, unmodified_variable);
    defer found_variable.deinit();

    var found_field = try testing.analyze(no_recursion, .zig, assigned_field);
    defer found_field.deinit();

    var found_fn = try testing.analyze(no_recursion, .zig, assigned_variable);
    defer found_fn.deinit();

    try std.testing.expectEqual(@as(u32, 1), found_variable.count());
    try std.testing.expectEqual(@as(u32, 1), found_field.count());
    try std.testing.expectEqual(@as(u32, 1), found_fn.count());
    try testing.expect_quiet(no_recursion, .zig, overwritten);
}

test "TIGER-686 zig nested ArrayList and slice of ArrayList close cycles" {
    const nested_loop =
        \\const std = @import("std");
        \\
        \\const Node = struct {
        \\    rows: std.ArrayList(std.ArrayList(*Node)),
        \\
        \\    fn walk(node: *Node) void {
        \\        for (node.rows.items) |row| {
        \\            for (row.items) |kid| kid.walk();
        \\        }
        \\    }
        \\};
        \\
    ;

    const nested_index =
        \\const std = @import("std");
        \\
        \\const Node = struct {
        \\    rows: std.ArrayList(std.ArrayList(*Node)),
        \\
        \\    fn walk(node: *Node) void {
        \\        node.rows.items[0].items[1].walk();
        \\    }
        \\};
        \\
    ;

    const slice_of_list =
        \\const std = @import("std");
        \\
        \\const Node = struct {
        \\    rows: []std.ArrayList(*Node),
        \\
        \\    fn walk(node: *Node) void {
        \\        for (node.rows) |row| {
        \\            for (row.items) |kid| kid.walk();
        \\        }
        \\    }
        \\};
        \\
    ;

    const slice_of_unmanaged =
        \\const std = @import("std");
        \\
        \\const Node = struct {
        \\    rows: []std.ArrayListUnmanaged(*Node),
        \\
        \\    fn walk(node: *Node) void {
        \\        for (node.rows) |row| {
        \\            for (row.items) |kid| kid.walk();
        \\        }
        \\    }
        \\};
        \\
    ;

    try testing.expect_anchors(no_recursion, .zig, nested_loop, &.{.{ 8, 35 }});
    try testing.expect_anchors(no_recursion, .zig, nested_index, &.{.{ 7, 9 }});
    try testing.expect_anchors(no_recursion, .zig, slice_of_list, &.{.{ 8, 35 }});
    try testing.expect_anchors(no_recursion, .zig, slice_of_unmanaged, &.{.{ 8, 35 }});
}

test "a zig field keeps its function until the variable or the field itself changes" {
    const kept =
        \\const Held = struct {
        \\    count: u32 = 0,
        \\    run: *const fn (u32) u32 = stop,
        \\};
        \\
        \\fn stop(n: u32) u32 {
        \\    return n;
        \\}
        \\
        \\fn beside(n: u32) u32 {
        \\    var held: Held = .{};
        \\    held.run = beside;
        \\    held.count += 1;
        \\    held.count = 2;
        \\    return held.run(n - 1);
        \\}
        \\
        \\fn within(n: u32) u32 {
        \\    var held: Held = .{};
        \\    held.run = within;
        \\    held.count = held.run(n - 1);
        \\    return held.count;
        \\}
        \\
    ;

    const changed =
        \\const Held = struct {
        \\    count: u32 = 0,
        \\    run: *const fn (u32) u32 = stop,
        \\};
        \\
        \\fn replace(held: *Held) u32 {
        \\    held.run = stop;
        \\    return 1;
        \\}
        \\
        \\fn stop(n: u32) u32 {
        \\    return n;
        \\}
        \\
        \\fn assigned(n: u32) u32 {
        \\    var held: Held = .{};
        \\    var seen: u32 = 0;
        \\    held.run = assigned;
        \\    seen = replace(&held);
        \\    return held.run(n - 1) + seen;
        \\}
        \\
        \\fn nested(n: u32) u32 {
        \\    var held: Held = .{};
        \\    var seen: u32 = 0;
        \\    held.run = nested;
        \\    seen = blk: {
        \\        held.run = stop;
        \\        break :blk 2;
        \\    };
        \\    return held.run(n - 1) + seen;
        \\}
        \\
        \\fn spread(n: u32) u32 {
        \\    var held: Held = .{};
        \\    var seen: u32 = 0;
        \\    held.run = spread;
        \\    held, seen = .{ Held{}, 3 };
        \\    return held.run(n - 1) + seen;
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .zig, kept, &.{ .{ 15, 12 }, .{ 21, 18 } });
    try testing.expect_quiet(no_recursion, .zig, changed);
}

test "a zig module variable set by a destructuring assignment may hold another function" {
    const set_once =
        \\const Handler = struct {
        \\    run: *const fn (u32) void,
        \\};
        \\
        \\var handler: Handler = .{ .run = walk };
        \\
        \\fn stop(n: u32) void {
        \\    _ = n;
        \\}
        \\
        \\fn walk(n: u32) void {
        \\    if (n == 0) return;
        \\    handler.run(n - 1);
        \\}
        \\
    ;

    const spread = set_once ++
        \\
        \\pub fn change() u32 {
        \\    var seen: u32 = 0;
        \\    handler, seen = .{ Handler{ .run = stop }, 1 };
        \\    return seen;
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .zig, set_once, &.{.{ 13, 5 }});
    try testing.expect_quiet(no_recursion, .zig, spread);
}

const assignment_program_head =
    \\const Held = struct {
    \\    other: u32 = 0,
    \\    run: *const fn (u32) u32 = first,
    \\};
    \\
    \\fn first(n: u32) u32 {
    \\    return n;
    \\}
    \\
    \\fn drive(n: u32) void {
    \\    var held: Held = .{};
    \\    var spare: Held = .{};
    \\
;

const assignment_programs_max: u32 = 64;

const assignment_statements = [_][]const u8{
    "held = .{ .run = first };",
    "held, spare = pair();",
    "held.* = .{ .run = first };",
    "held.other += 1;",
    "held.other = 1;",
    "held.other = held.run(n);",
    "held.run = first;",
    "held.run = pick(&held);",
    "held.run(n);",
    "if (n > 1) held.run = first;",
    "if (n > 2) { held.run = first; held.run(n); }",
    "if (n > 3) { held.run(n); spare.run(n); }",
    "spare = blk: { held.run = first; break :blk .{}; };",
    "spare = held;",
    "spare.other = held.run(held.run(n));",
    "spare.run = first;",
    "spare.run = held.run;",
    "spare.run(n);",
    "take(&held);",
    "take(&spare.other);",
    "while (n > 4) { spare.other += 1; held.run(n); }",
    "{ held.other = 2; held.run(n); }",
    "{ held = spare; } held.run(n);",
    "const kept{d} = held.run(n);",
    "const seen{d} = held.run(count_of(&held));",
};

const assignment_statements_max: u32 = 24;
const AssignmentCounts = std.EnumArray(std.meta.Tag(ZigLocalAssignment), u32);

test "the latest assignment found through the writes agrees with a walk over the block" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    var counts: AssignmentCounts = .initFill(0);

    for (0..assignment_programs_max) |_| try assignments_agree(random.random(), &counts);

    for (counts.values) |count| {
        try std.testing.expect(count >= @divExact(assignment_programs_max, 4));
    }
}

fn assignments_agree(random: std.Random, counts: *AssignmentCounts) !void {
    const gpa = std.testing.allocator;
    const source = try assignment_source(gpa, random);
    defer gpa.free(source);

    errdefer std.debug.print("{s}\n", .{source});

    var fixture: testing.Fixture = undefined;

    try fixture.init(.zig, source);
    defer fixture.deinit();

    const context = &fixture.context;

    for (context.front.nodes_of(.call)) |node| {
        const call = context.view(node).zig;
        const target = zig_unwrap_callable(call.child_first() orelse continue);
        if (target.kind() != .field_access) continue;

        const block = zig_enclosing_block(call) orelse continue;
        const receiver = zig_unwrap_callable(target.child_first().?);

        for ([_]?[]const u8{ null, "other", "run" }) |field_name| {
            const query: ZigAssignmentQuery = .{
                .binding = zig_local_mutable_binding(context, receiver).?,
                .call = call,
                .field_name = field_name,
            };

            const walked = assignment_walked(context, block, &query);
            const found = zig_latest_assignment(context, block, &query);

            try std.testing.expectEqual(assigned_node(walked), assigned_node(found));
            try std.testing.expectEqual(std.meta.activeTag(walked), std.meta.activeTag(found));

            counts.getPtr(walked).* += 1;
        }
    }
}

fn assigned_node(assigned: ZigLocalAssignment) ?u32 {
    return switch (assigned) {
        .direct, .whole => |value| value.index(),
        .none => null,
    };
}

fn assignment_walked(
    context: *const Context,
    block: ZigView,
    query: *const ZigAssignmentQuery,
) ZigLocalAssignment {
    const call_offset = query.call.span().offset;
    var latest: ZigLocalAssignment = .none;
    var statements = block.children();

    for (0..statements.remaining) |_| {
        const statement = statements.next() orelse break;
        if (statement.span().offset >= call_offset) break;

        const assigned: ZigLocalAssignment = if (statement.span().contains(call_offset))
            .none
        else
            zig_statement_assignment(context, statement, query);

        if (assigned == .none) {
            if (statement_changes(context, statement, query.binding)) latest = .none;
        } else {
            latest = assigned;
        }
    }

    return latest;
}

fn statement_changes(context: *const Context, statement: ZigView, binding: u32) bool {
    const bindings = context.front.bindings();

    for (statement.index() + 1..context.front.node_count()) |node| {
        const named = context.view(@intCast(node)).zig;
        if (named.span().offset >= statement.span().end()) return false;
        if (named.kind() != .identifier_node) continue;

        const reference = bindings.reference_bound_named(named.span()) orelse continue;
        if (bindings.reference_at(reference).resolution.bound != binding) continue;

        const place = place_named(named);
        const holder = place.parent().?;
        const leads = holder.child_first().?.index() == place.index();

        const changes = switch (holder.kind()) {
            .address_of => true,
            .assign, .assign_add => leads and holder.index() != statement.index(),
            .assign_destructure => holder.children().last().?.index() != place.index(),
            else => false,
        };

        if (changes) return true;
    }

    return false;
}

fn place_named(named: ZigView) ZigView {
    assert(named.kind() == .identifier_node);
    assert(named.index() < named.tree.count());

    var place = named;

    for (0..frame_depth_max) |_| {
        const holder = place.parent() orelse break;

        switch (holder.kind()) {
            .deref, .field_access => place = holder,
            else => break,
        }
    }

    assert(place.index() <= named.index());

    return place;
}

fn assignment_source(gpa: std.mem.Allocator, random: std.Random) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, assignment_program_head);

    for (0..random.intRangeAtMost(u32, 1, assignment_statements_max)) |ordinal| {
        const chosen = assignment_statements[
            random.uintLessThan(u32, assignment_statements.len)
        ];

        const text = try std.mem.replaceOwned(
            u8,
            gpa,
            chosen,
            "{d}",
            &.{@as(u8, @intCast('a' + ordinal))},
        );

        defer gpa.free(text);

        try source.print(gpa, "    {s}\n", .{text});
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}
