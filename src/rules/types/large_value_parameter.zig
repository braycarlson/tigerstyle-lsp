const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const testing = @import("../testing.zig");
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const ZigKind = scylla.zig.Kind;
const ZigView = scylla.zig.View;

const BindingTarget = struct {
    class: Bindings.Class,
    name_offset: u32,
    node: u32,
};

const CallReturn = struct {
    fn_node: u32,
    returned_node: u32,
};

const Combine = enum {
    extern_struct,
    max,
    sum,
};

const ContainerFields = struct {
    child_next: u32,
    combine: Combine,
    depth: u16,
    environment: u16,
    need_colon: bool,
    unit: SizeUnit,
};

const ContainerKind = enum {
    @"enum",
    extern_struct,
    normal_struct,
    normal_union,
    @"opaque",
    packed_struct,
    packed_union,
};

const EnvFrame = struct {
    binding_count: u8,
    bindings: [generic_parameter_max]GenericBinding,
    fn_node: u32,
    parent: u16,
};

const EnvNode = struct {
    environment: u16,
    node: u32,
};

const EvalNode = struct {
    depth: u32,
    environment: u16,
    node: u32,
    unit: SizeUnit,
};

const EvalWork = union(enum) {
    apply: ZigKind,
    eval: EnvNode,
};

const GenericBinding = struct {
    argument_environment: u16,
    argument_node: u32,
    parameter_name: []const u8,
    parameter_offset: u32,
};

const Layout = struct {
    align_bytes: u32,
    size: u64,

    const zero: Layout = .{ .align_bytes = 1, .size = 0 };
};

const ParameterSlot = struct {
    is_comptime: bool,
    name_position: ?u32,
    proto_node: u32,
    slot_end: u32,
    slot_start: u32,
};

const SizeTask = union(enum) {
    align_override: u32,
    align_tail,
    bits_to_int_layout,
    bits_to_vector_bytes,
    combine: Combine,
    container_fields: ContainerFields,
    error_union_wrap,
    eval: EvalNode,
    multiply: u64,
    optional_wrap,
    tagged_union_combine: Layout,
    tagged_union_wrap: Layout,
};

const SizeUnit = enum {
    bits,
    bytes,
};

const SortCallKind = enum {
    comparator,
    none,
    sort_context,
};

const FixedParameters = enum { after_receiver, every, none };

const ExemptFunctions = struct {
    count: u32,
    fixed: [exempt_function_max]FixedParameters,
    nodes: [exempt_function_max]u32,

    fn add(exempt: *ExemptFunctions, node: u32, fixed: FixedParameters) void {
        assert(exempt.count <= exempt_function_max);
        assert(node != node_none);
        assert(fixed != .none);

        for (exempt.nodes[0..exempt.count], 0..) |held, index| {
            if (held != node) continue;
            if (fixed == .every) exempt.fixed[index] = .every;

            return;
        }

        if (exempt.count >= exempt_function_max) return;

        exempt.fixed[exempt.count] = fixed;
        exempt.nodes[exempt.count] = node;
        exempt.count += 1;
    }

    fn fixed_of(exempt: *const ExemptFunctions, node: u32) FixedParameters {
        assert(exempt.count <= exempt_function_max);
        assert(node != node_none);

        for (exempt.nodes[0..exempt.count], 0..) |held, index| {
            if (held == node) return exempt.fixed[index];
        }

        return .none;
    }
};

const EnvPool = struct {
    count: u16,
    frames: [environment_frame_max]EnvFrame,

    fn push_call_frame(
        pool: *EnvPool,
        context: *const Context,
        options: struct { call_node: u32, fn_node: u32 },
        caller_environment: u16,
    ) ?u16 {
        assert(pool.count <= environment_frame_max);
        assert(caller_environment <= pool.count);
        assert(options.fn_node < context.front.node_count());
        assert(options.call_node < context.front.node_count());

        if (pool.count >= environment_frame_max) return null;

        const fn_view = context.view(options.fn_node).zig;
        const function = fn_view.as_function() orelse return null;
        const proto = function.prototype() orelse return null;
        const call = context.view(options.call_node).zig.as_call() orelse return null;
        const open = proto.token_first(.paren_open) orelse return null;
        const close = proto.token_first(.paren_close) orelse return null;
        if (open >= close) return null;

        var frame: EnvFrame = .{
            .binding_count = 0,
            .bindings = undefined,
            .fn_node = options.fn_node,
            .parent = caller_environment,
        };

        bind_generic_parameters(
            context,
            proto,
            call,
            .{ .close = close, .open = open },
            caller_environment,
            &frame,
        );

        pool.frames[pool.count] = frame;
        pool.count += 1;

        return pool.count;
    }

    fn lookup_ident(
        pool: *const EnvPool,
        context: *const Context,
        ident_node: u32,
        environment_in: u16,
    ) ?EnvNode {
        assert(pool.count <= environment_frame_max);
        assert(ident_node < context.front.node_count());

        if (environment_in == environment_none) return null;

        const view = context.view(ident_node).zig;
        const name = view.text(context.source);
        const offset = view.span().offset;
        const target = lookup_binding(context, ident_node);

        if (target) |bound| {
            if (bound.class != .parameter) return null;
            return pool.find_by_offset(environment_in, bound.name_offset);
        }

        return pool.find_by_name(context, environment_in, name, offset);
    }

    fn find_by_offset(
        pool: *const EnvPool,
        environment_in: u16,
        parameter_offset: u32,
    ) ?EnvNode {
        assert(pool.count <= environment_frame_max);
        assert(environment_in <= pool.count);

        var environment = environment_in;

        for (0..environment_frame_max) |_| {
            if (environment == environment_none) return null;

            const frame = &pool.frames[environment - 1];

            for (frame.bindings[0..frame.binding_count]) |binding| {
                if (binding.parameter_offset == parameter_offset) {
                    return .{
                        .environment = binding.argument_environment,
                        .node = binding.argument_node,
                    };
                }
            }

            environment = frame.parent;
        }

        return null;
    }

    fn find_by_name(
        pool: *const EnvPool,
        context: *const Context,
        environment_in: u16,
        name: []const u8,
        use_offset: u32,
    ) ?EnvNode {
        assert(pool.count <= environment_frame_max);
        assert(environment_in <= pool.count);
        assert(name.len > 0);
        assert(use_offset <= context.source.len);

        var environment = environment_in;

        for (0..environment_frame_max) |_| {
            if (environment == environment_none) return null;

            const frame = &pool.frames[environment - 1];

            if (context.view(frame.fn_node).span().contains(use_offset)) {
                for (frame.bindings[0..frame.binding_count]) |binding| {
                    if (std.mem.eql(u8, binding.parameter_name, name)) {
                        return .{
                            .environment = binding.argument_environment,
                            .node = binding.argument_node,
                        };
                    }
                }
            }

            environment = frame.parent;
        }

        return null;
    }
};

const EvalMachine = struct {
    value_count: u32,
    values: [eval_stack_max]u64,
    work: [eval_stack_max]EvalWork,
    work_count: u32,

    fn push_eval_value(machine: *EvalMachine, value: u64) bool {
        assert(machine.value_count <= eval_stack_max);
        assert(machine.work_count <= eval_stack_max);
        assert(value <= eval_value_max);

        if (machine.value_count >= eval_stack_max) return false;

        machine.values[machine.value_count] = value;
        machine.value_count += 1;

        return true;
    }

    fn push_eval_work(machine: *EvalMachine, item: EvalWork) bool {
        assert(machine.value_count <= eval_stack_max);
        assert(machine.work_count <= eval_stack_max);

        if (machine.work_count >= eval_stack_max) return false;

        machine.work[machine.work_count] = item;
        machine.work_count += 1;

        return true;
    }

    fn evaluate(
        machine: *EvalMachine,
        context: *const Context,
        envs: *const EnvPool,
        root_node: u32,
        root_environment: u16,
    ) ?u32 {
        assert(root_node < context.front.node_count());
        assert(root_environment <= envs.count);
        assert(context.front.language == .zig);

        machine.value_count = 0;
        machine.work_count = 1;
        machine.work[0] = .{ .eval = .{ .environment = root_environment, .node = root_node } };

        for (0..eval_steps_max) |_| {
            if (machine.work_count == 0) break;

            machine.work_count -= 1;

            switch (machine.work[machine.work_count]) {
                .apply => |operator| {
                    if (machine.value_count < 2) return null;

                    const right = machine.values[machine.value_count - 1];
                    const left = machine.values[machine.value_count - 2];

                    machine.value_count -= 2;

                    const result = apply_binary_uint(
                        operator,
                        .{ .left = left, .right = right },
                    ) orelse return null;

                    if (!machine.push_eval_value(result)) return null;
                },
                .eval => |entry| {
                    if (!machine.step_eval_uint(context, envs, entry)) return null;
                },
            }
        }

        if (machine.work_count != 0) return null;
        if (machine.value_count != 1) return null;

        const held = machine.values[0];

        assert(held <= eval_value_max);

        const narrowed: u32 = @intCast(held);

        assert(narrowed == held);

        return narrowed;
    }

    fn step_eval_uint(
        machine: *EvalMachine,
        context: *const Context,
        envs: *const EnvPool,
        entry: EnvNode,
    ) bool {
        assert(entry.node < context.front.node_count());
        assert(machine.work_count <= eval_stack_max);

        const view = context.view(entry.node).zig;

        switch (view.kind()) {
            .number_literal => {
                const number = parse_uint_literal(view.text(context.source)) orelse return false;
                return machine.push_eval_value(number);
            },
            .grouped_expression => {
                const inner = view.child_first() orelse return false;

                return machine.push_eval_work(.{
                    .eval = .{ .environment = entry.environment, .node = inner.index() },
                });
            },
            .identifier_node, .field_access => {
                if (view.kind() == .identifier_node) {
                    if (envs.lookup_ident(context, entry.node, entry.environment)) |bound| {
                        return machine.push_eval_work(.{ .eval = bound });
                    }
                }

                const target = resolve_expression(context, entry.node) orelse return false;
                if (target == entry.node) return false;

                return machine.push_eval_work(.{
                    .eval = .{ .environment = entry.environment, .node = target },
                });
            },
            .add, .bit_and, .bit_or, .bit_xor, .div, .mod, .mul, .shl, .shr, .sub => {
                var children = view.children();
                const left = children.next() orelse return false;
                const right = children.next() orelse return false;

                if (!machine.push_eval_work(.{ .apply = view.kind() })) return false;

                if (!machine.push_eval_work(.{
                    .eval = .{ .environment = entry.environment, .node = right.index() },
                })) return false;

                return machine.push_eval_work(.{
                    .eval = .{ .environment = entry.environment, .node = left.index() },
                });
            },
            else => return false,
        }
    }
};

const SizeMachine = struct {
    envs: EnvPool,
    task_count: u32,
    tasks: [size_stack_max]SizeTask,
    value_count: u32,
    values: [size_stack_max]Layout,

    fn push_size_task(machine: *SizeMachine, task: *const SizeTask) bool {
        assert(machine.task_count <= size_stack_max);
        assert(machine.value_count <= size_stack_max);

        if (machine.task_count >= size_stack_max) return false;

        machine.tasks[machine.task_count] = task.*;
        machine.task_count += 1;

        return true;
    }

    fn push_size_value(machine: *SizeMachine, value: Layout) bool {
        assert(machine.task_count <= size_stack_max);
        assert(machine.value_count <= size_stack_max);
        assert(value.size <= size_value_max);
        assert(value.align_bytes >= 1);
        assert(std.math.isPowerOfTwo(value.align_bytes));

        if (machine.value_count >= size_stack_max) return false;

        machine.values[machine.value_count] = value;
        machine.value_count += 1;

        return true;
    }

    fn push_size_eval(
        machine: *SizeMachine,
        options: struct { depth: u32, node: u32 },
        unit: SizeUnit,
        environment: u16,
    ) bool {
        assert(options.node != node_none);
        assert(options.depth <= resolve_depth_max);
        assert(environment <= machine.envs.count);

        const task: SizeTask = .{
            .eval = .{
                .depth = options.depth,
                .environment = environment,
                .node = options.node,
                .unit = unit,
            },
        };

        return machine.push_size_task(&task);
    }

    fn compute(machine: *SizeMachine, context: *const Context, root_node: u32) u32 {
        assert(root_node < context.front.node_count());
        assert(context.front.language == .zig);

        machine.envs.count = 0;
        machine.task_count = 1;
        machine.value_count = 0;

        machine.tasks[0] = .{
            .eval = .{
                .depth = 0,
                .environment = environment_none,
                .node = root_node,
                .unit = .bytes,
            },
        };

        for (0..size_steps_max) |_| {
            if (machine.task_count == 0) break;

            machine.task_count -= 1;

            const task = machine.tasks[machine.task_count];

            if (!machine.step_size_task(context, &task)) return 0;
        }

        if (machine.task_count != 0) return 0;
        if (machine.value_count != 1) return 0;

        const total = machine.values[0].size;

        assert(total <= size_value_max);

        const bytes: u32 = @intCast(total);

        assert(bytes == total);

        return bytes;
    }

    fn step_size_task(machine: *SizeMachine, context: *const Context, task: *const SizeTask) bool {
        assert(machine.task_count < size_stack_max);
        assert(machine.value_count <= size_stack_max);

        return switch (task.*) {
            .align_override => |forced| machine.apply_align_override(forced),
            .align_tail => machine.apply_align_tail(),
            .bits_to_int_layout => machine.apply_bits_to_int_layout(),
            .bits_to_vector_bytes => machine.apply_bits_to_vector_bytes(),
            .combine => |mode| machine.apply_combine(mode),
            .container_fields => |*fields| machine.step_container_fields(context, fields),
            .error_union_wrap => machine.apply_error_union_wrap(),
            .eval => |*item| machine.step_size_eval(context, item),
            .multiply => |factor| machine.apply_multiply(factor),
            .optional_wrap => machine.apply_optional_wrap(),
            .tagged_union_combine => |floor| machine.apply_tagged_union_combine(floor),
            .tagged_union_wrap => |tag| machine.apply_tagged_union_wrap(tag),
        };
    }

    fn apply_align_override(machine: *SizeMachine, forced: u32) bool {
        assert(forced >= 1);
        assert(std.math.isPowerOfTwo(forced));

        if (machine.value_count == 0) return false;

        machine.values[machine.value_count - 1].align_bytes = forced;

        return true;
    }

    fn apply_align_tail(machine: *SizeMachine) bool {
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];

        assert(top.align_bytes >= 1);

        top.size = align_up(top.size, top.align_bytes);

        return true;
    }

    fn apply_bits_to_int_layout(machine: *SizeMachine) bool {
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];

        assert(top.size <= size_value_max);

        top.* = int_abi_layout(top.size);

        return true;
    }

    fn apply_bits_to_vector_bytes(machine: *SizeMachine) bool {
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];

        assert(top.size <= size_value_max);

        top.* = .{ .align_bytes = 1, .size = bits_to_bytes(top.size) };

        return true;
    }

    fn apply_combine(machine: *SizeMachine, mode: Combine) bool {
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count < 2) return false;

        const rhs = machine.values[machine.value_count - 1];

        machine.value_count -= 1;

        const lhs = machine.values[machine.value_count - 1];
        const align_bytes = @max(lhs.align_bytes, rhs.align_bytes);

        assert(align_bytes >= 1);

        const size: u64 = switch (mode) {
            .extern_struct => @min(align_up(lhs.size, rhs.align_bytes) + rhs.size, size_value_max),
            .max => @max(lhs.size, rhs.size),
            .sum => @min(lhs.size + rhs.size, size_value_max),
        };

        machine.values[machine.value_count - 1] = .{ .align_bytes = align_bytes, .size = size };

        return true;
    }

    fn apply_error_union_wrap(machine: *SizeMachine) bool {
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];
        const align_bytes = @max(top.align_bytes, error_set_bytes);

        assert(align_bytes >= error_set_bytes);

        top.align_bytes = align_bytes;
        top.size = align_up(@min(top.size + error_set_bytes, size_value_max), align_bytes);

        return true;
    }

    fn apply_multiply(machine: *SizeMachine, factor: u64) bool {
        assert(machine.value_count <= size_stack_max);
        assert(factor <= size_value_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];
        const product = top.size *| factor;

        top.size = @min(product, size_value_max);

        return true;
    }

    fn apply_optional_wrap(machine: *SizeMachine) bool {
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];

        assert(top.align_bytes >= 1);

        top.size = align_up(@min(top.size + 1, size_value_max), top.align_bytes);

        return true;
    }

    fn apply_tagged_union_combine(machine: *SizeMachine, floor: Layout) bool {
        assert(floor.align_bytes >= 1);
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count < 2) return false;

        const evaluated_tag = machine.values[machine.value_count - 1];

        machine.value_count -= 1;

        const payload = machine.values[machine.value_count - 1];
        const tag_align = @max(evaluated_tag.align_bytes, floor.align_bytes);
        const tag_size = @max(evaluated_tag.size, floor.size);
        const align_bytes = @max(payload.align_bytes, tag_align);
        const total = @min(payload.size + tag_size, size_value_max);

        machine.values[machine.value_count - 1] = .{
            .align_bytes = align_bytes,
            .size = align_up(total, align_bytes),
        };

        return true;
    }

    fn apply_tagged_union_wrap(machine: *SizeMachine, tag: Layout) bool {
        assert(tag.align_bytes >= 1);
        assert(machine.value_count <= size_stack_max);

        if (machine.value_count == 0) return false;

        const top = &machine.values[machine.value_count - 1];
        const align_bytes = @max(top.align_bytes, tag.align_bytes);
        const total = @min(top.size + tag.size, size_value_max);

        top.* = .{ .align_bytes = align_bytes, .size = align_up(total, align_bytes) };

        return true;
    }

    fn step_size_eval(machine: *SizeMachine, context: *const Context, item: *const EvalNode) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth <= resolve_depth_max);

        if (item.depth >= resolve_depth_max) return machine.push_size_value(.zero);

        const view = context.view(item.node).zig;

        switch (view.kind()) {
            .grouped_expression => {
                const inner = view.child_first() orelse return machine.push_size_value(.zero);

                return machine.push_size_eval(
                    .{ .depth = item.depth + 1, .node = inner.index() },
                    item.unit,
                    item.environment,
                );
            },
            .identifier_node, .field_access => return machine.step_named_type(context, item),
            .ptr_type => {
                if (pointer_type_is_slice(context, item.node)) {
                    const layout: Layout = if (item.unit == .bytes)
                        .{ .align_bytes = pointer_bytes, .size = slice_bytes }
                    else
                        .zero;

                    return machine.push_size_value(layout);
                }

                const layout: Layout = if (item.unit == .bytes)
                    .{ .align_bytes = pointer_bytes, .size = pointer_bytes }
                else
                    .{ .align_bytes = 1, .size = pointer_bits };

                return machine.push_size_value(layout);
            },
            .error_set_decl, .merge_error_sets => {
                const layout: Layout = if (item.unit == .bytes)
                    .{ .align_bytes = error_set_bytes, .size = error_set_bytes }
                else
                    .zero;

                return machine.push_size_value(layout);
            },
            .optional_type => return machine.step_optional_type(context, item),
            .error_union => {
                if (item.unit == .bits) return machine.push_size_value(.zero);

                const children = view.children();
                const payload = children.last() orelse return machine.push_size_value(.zero);
                const wrap: SizeTask = .error_union_wrap;
                if (!machine.push_size_task(&wrap)) return false;

                return machine.push_size_eval(
                    .{ .depth = item.depth + 1, .node = payload.index() },
                    .bytes,
                    item.environment,
                );
            },
            .array_type => return machine.step_array_type(context, item),
            .builtin_call => return machine.step_builtin_type(context, item),
            .container_decl, .root, .tagged_union => {
                return machine.step_container_type(context, item);
            },
            .call => return machine.step_call_type(context, item),
            else => return machine.push_size_value(.zero),
        }
    }

    fn step_optional_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        const view = context.view(item.node).zig;
        const child = view.child_first() orelse return machine.push_size_value(.zero);

        if (item.unit == .bytes) {
            const has_niche = optional_child_has_niche(
                context,
                machine,
                child.index(),
                item.environment,
            );

            if (!has_niche) {
                const wrap: SizeTask = .optional_wrap;
                if (!machine.push_size_task(&wrap)) return false;
            }
        }

        return machine.push_size_eval(
            .{ .depth = item.depth + 1, .node = child.index() },
            item.unit,
            item.environment,
        );
    }

    fn step_call_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        const target = call_type_return(context, item.node) orelse {
            return machine.push_size_value(.zero);
        };

        const child_environment = machine.envs.push_call_frame(
            context,
            .{ .call_node = item.node, .fn_node = target.fn_node },
            item.environment,
        ) orelse return machine.push_size_value(.zero);

        return machine.push_size_eval(
            .{ .depth = item.depth + 1, .node = target.returned_node },
            item.unit,
            child_environment,
        );
    }

    fn step_named_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        const view = context.view(item.node).zig;

        if (view.kind() == .identifier_node) {
            const text = view.text(context.source);
            if (primitive_layout(text, item.unit)) |layout| return machine.push_size_value(layout);

            if (machine.envs.lookup_ident(context, item.node, item.environment)) |bound| {
                return machine.push_size_eval(
                    .{ .depth = item.depth + 1, .node = bound.node },
                    item.unit,
                    bound.environment,
                );
            }
        }

        const resolved = machine.resolve_expression_in_environment(
            context,
            item.node,
            item.environment,
        ) orelse {
            return machine.push_size_value(.zero);
        };

        if (resolved.node == item.node) {
            if (resolved.environment == item.environment) return machine.push_size_value(.zero);
        }

        return machine.push_size_eval(
            .{ .depth = item.depth + 1, .node = resolved.node },
            item.unit,
            resolved.environment,
        );
    }

    fn resolve_expression_in_environment(
        machine: *SizeMachine,
        context: *const Context,
        start_node: u32,
        start_environment: u16,
    ) ?EnvNode {
        assert(start_node < context.front.node_count());
        assert(start_environment <= machine.envs.count);
        assert(context.front.language == .zig);

        var segments: [resolve_depth_max][]const u8 = undefined;
        var segment_count: u32 = 0;
        var current = start_node;
        var environment = start_environment;

        for (0..resolve_steps_max) |_| {
            const view = context.view(current).zig;

            switch (view.kind()) {
                .grouped_expression => {
                    current = (view.child_first() orelse return null).index();
                },
                .field_access => {
                    if (segment_count >= resolve_depth_max) return null;

                    const member = field_member_name(context, current) orelse return null;

                    segments[segment_count] = member;
                    segment_count += 1;
                    current = (view.child_first() orelse return null).index();
                },
                .identifier_node => {
                    if (machine.step_resolve_ident(context, &current, &environment)) continue;
                    if (segment_count > 0) return null;

                    const moved = current != start_node or environment != start_environment;
                    if (!moved) return null;
                    return .{ .environment = environment, .node = current };
                },
                .builtin_call => if (is_builtin_named(context, current, "@This")) {
                    current = enclosing_container(context, current);
                } else {
                    if (segment_count != 0) return null;
                    return .{ .environment = environment, .node = current };
                },
                .call => {
                    if (segment_count == 0) return .{ .environment = environment, .node = current };
                    if (!machine.step_resolve_call(context, &current, &environment)) return null;
                },
                .container_decl, .root, .tagged_union => {
                    if (segment_count == 0) return .{ .environment = environment, .node = current };

                    segment_count -= 1;
                    current = find_member_const_value(
                        context,
                        current,
                        segments[segment_count],
                    ) orelse return null;
                },
                else => {
                    if (segment_count != 0) return null;
                    return .{ .environment = environment, .node = current };
                },
            }
        }

        return null;
    }

    fn step_resolve_ident(
        machine: *const SizeMachine,
        context: *const Context,
        current: *u32,
        environment: *u16,
    ) bool {
        assert(current.* < context.front.node_count());
        assert(environment.* <= machine.envs.count);

        if (machine.envs.lookup_ident(context, current.*, environment.*)) |bound| {
            current.* = bound.node;
            environment.* = bound.environment;

            return true;
        }

        if (resolve_bound_const_value(context, current.*)) |value| {
            current.* = value;

            return true;
        }

        return false;
    }

    fn step_resolve_call(
        machine: *SizeMachine,
        context: *const Context,
        current: *u32,
        environment: *u16,
    ) bool {
        assert(current.* < context.front.node_count());
        assert(environment.* <= machine.envs.count);

        const target = call_type_return(context, current.*) orelse return false;

        const child_environment = machine.envs.push_call_frame(
            context,
            .{ .call_node = current.*, .fn_node = target.fn_node },
            environment.*,
        ) orelse return false;

        current.* = target.returned_node;
        environment.* = child_environment;

        return true;
    }

    fn step_array_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        if (item.unit == .bits) return machine.push_size_value(.zero);

        const view = context.view(item.node).zig;
        const close = view.token_first(.bracket_close) orelse return machine.push_size_value(.zero);
        const has_sentinel = if (view.token_first(.colon)) |colon| colon < close else false;
        var children = view.children();
        var node_length: ?u32 = null;
        var node_element: ?u32 = null;

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;

            if (child.token_end() <= close) {
                if (node_length == null) node_length = child.index();

                continue;
            }

            if (child.token_start() > close) {
                node_element = child.index();

                break;
            }
        }

        const array_length = node_length orelse return machine.push_size_value(.zero);
        const array_element = node_element orelse return machine.push_size_value(.zero);

        const count = eval_const_uint(
            context,
            &machine.envs,
            array_length,
            item.environment,
        ) orelse {
            return machine.push_size_value(.zero);
        };

        const count_total: u64 = @min(
            @as(u64, count) + @intFromBool(has_sentinel),
            size_value_max,
        );

        if (count_total == 0) return machine.push_size_value(.zero);

        const multiply: SizeTask = .{ .multiply = count_total };
        if (!machine.push_size_task(&multiply)) return false;

        return machine.push_size_eval(
            .{ .depth = item.depth + 1, .node = array_element },
            .bytes,
            item.environment,
        );
    }

    fn step_builtin_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        if (is_builtin_named(context, item.node, "@This")) {
            const container = enclosing_container(context, item.node);

            return machine.push_size_eval(
                .{ .depth = item.depth + 1, .node = container },
                item.unit,
                item.environment,
            );
        }

        if (!is_builtin_named(context, item.node, "@Vector")) return machine.push_size_value(.zero);

        const call = context.view(item.node).zig.as_call() orelse {
            return machine.push_size_value(.zero);
        };

        var arguments = call.arguments();
        const argument_length = arguments.next() orelse return machine.push_size_value(.zero);
        const argument_element = arguments.next() orelse return machine.push_size_value(.zero);

        const count = eval_const_uint(
            context,
            &machine.envs,
            argument_length.index(),
            item.environment,
        ) orelse {
            return machine.push_size_value(.zero);
        };

        if (count == 0) return machine.push_size_value(.zero);

        if (item.unit == .bytes) {
            const convert: SizeTask = .bits_to_vector_bytes;
            if (!machine.push_size_task(&convert)) return false;
        }

        const multiply: SizeTask = .{ .multiply = count };
        if (!machine.push_size_task(&multiply)) return false;

        return machine.push_size_eval(
            .{ .depth = item.depth + 1, .node = argument_element.index() },
            .bits,
            item.environment,
        );
    }

    fn step_container_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        const kind = classify_container(context, item.node);

        switch (kind) {
            .@"opaque" => return machine.push_size_value(.zero),
            .@"enum" => return machine.step_enum_type(context, item),
            .packed_struct, .packed_union => return machine.step_packed_container(
                context,
                item,
                kind == .packed_union,
            ),
            .extern_struct, .normal_struct => {
                if (item.unit == .bits) return machine.push_size_value(.zero);

                const tail: SizeTask = .align_tail;
                if (!machine.push_size_task(&tail)) return false;

                return machine.push_container_fields(
                    context,
                    item.node,
                    .{
                        .child_next = node_none,
                        .combine = if (kind == .extern_struct) .extern_struct else .sum,
                        .depth = @intCast(item.depth + 1),
                        .environment = item.environment,
                        .need_colon = false,
                        .unit = .bytes,
                    },
                );
            },
            .normal_union => return machine.step_normal_union(context, item),
        }
    }

    fn step_packed_container(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
        is_union: bool,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        if (item.unit == .bytes) {
            const convert: SizeTask = .bits_to_int_layout;
            if (!machine.push_size_task(&convert)) return false;
        }

        if (container_backing_type(context, item.node)) |backing| {
            return machine.push_size_eval(
                .{ .depth = item.depth + 1, .node = backing },
                .bits,
                item.environment,
            );
        }

        return machine.push_container_fields(
            context,
            item.node,
            .{
                .child_next = node_none,
                .combine = if (is_union) .max else .sum,
                .depth = @intCast(item.depth + 1),
                .environment = item.environment,
                .need_colon = is_union,
                .unit = .bits,
            },
        );
    }

    fn step_normal_union(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        if (item.unit == .bits) return machine.push_size_value(.zero);

        if (union_is_tagged(context, item.node)) {
            const fields = container_field_count(context, item.node);
            const tag_bits: u32 = if (fields <= 1) 0 else std.math.log2_int_ceil(u32, fields);
            const floor_tag = int_abi_layout(tag_bits);

            if (container_backing_type(context, item.node)) |backing| {
                const combine_task: SizeTask = .{ .tagged_union_combine = floor_tag };
                if (!machine.push_size_task(&combine_task)) return false;

                if (!machine.push_size_eval(
                    .{ .depth = item.depth + 1, .node = backing },
                    .bytes,
                    item.environment,
                )) return false;
            } else {
                const wrap: SizeTask = .{ .tagged_union_wrap = floor_tag };
                if (!machine.push_size_task(&wrap)) return false;
            }
        } else {
            const tail: SizeTask = .align_tail;
            if (!machine.push_size_task(&tail)) return false;
        }

        return machine.push_container_fields(
            context,
            item.node,
            .{
                .child_next = node_none,
                .combine = .max,
                .depth = @intCast(item.depth + 1),
                .environment = item.environment,
                .need_colon = true,
                .unit = .bytes,
            },
        );
    }

    fn step_enum_type(
        machine: *SizeMachine,
        context: *const Context,
        item: *const EvalNode,
    ) bool {
        assert(item.node < context.front.node_count());
        assert(item.depth < resolve_depth_max);

        if (container_backing_type(context, item.node)) |backing| {
            if (item.unit == .bytes) {
                const convert: SizeTask = .bits_to_int_layout;
                if (!machine.push_size_task(&convert)) return false;
            }

            return machine.push_size_eval(
                .{ .depth = item.depth + 1, .node = backing },
                .bits,
                item.environment,
            );
        }

        if (item.unit == .bits) return machine.push_size_value(.zero);

        const fields = container_field_count(context, item.node);
        const bits: u32 = if (fields <= 1) 0 else std.math.log2_int_ceil(u32, fields);

        return machine.push_size_value(int_abi_layout(bits));
    }

    fn push_container_fields(
        machine: *SizeMachine,
        context: *const Context,
        container_node: u32,
        template: ContainerFields,
    ) bool {
        assert(container_node < context.front.node_count());
        assert(template.depth <= resolve_depth_max);

        if (!machine.push_size_value(.zero)) return false;

        const view = context.view(container_node).zig;
        const first = view.tree.child_first_of(container_node) orelse return true;
        var fields = template;

        fields.child_next = first;

        const task: SizeTask = .{ .container_fields = fields };
        return machine.push_size_task(&task);
    }

    fn step_container_fields(
        machine: *SizeMachine,
        context: *const Context,
        fields: *const ContainerFields,
    ) bool {
        assert(machine.value_count > 0);
        assert(fields.depth <= resolve_depth_max);

        var current = fields.child_next;

        for (0..context.front.node_count()) |_| {
            if (current == node_none) return true;

            const view = context.view(current).zig;
            const after = view.tree.sibling_next_of(current) orelse node_none;

            const field_type = container_field_type(view, fields.need_colon) orelse {
                current = after;

                continue;
            };

            var rest = fields.*;

            rest.child_next = after;

            const task_next: SizeTask = .{ .container_fields = rest };
            const task_combine: SizeTask = .{ .combine = fields.combine };

            if (!machine.push_size_task(&task_next)) return false;
            if (!machine.push_size_task(&task_combine)) return false;

            if (fields.unit == .bytes) {
                const forced = field_explicit_align(
                    context,
                    &machine.envs,
                    view,
                    fields.environment,
                );

                if (forced) |align_bytes| {
                    const task_align: SizeTask = .{ .align_override = align_bytes };
                    if (!machine.push_size_task(&task_align)) return false;
                }
            }

            return machine.push_size_eval(
                .{ .depth = fields.depth, .node = field_type },
                fields.unit,
                fields.environment,
            );
        }

        return false;
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"If you don't mean a function argument to be copied when passed by " ++
                "value, and if the argument type is more than 16 bytes, then pass the argument " ++
                "as `*const`.\"",
        },
    },
    .code = "TS059",
    .default_on = false,
    .description = "A parameter larger than 16 bytes passed by value copies on every call; pass " ++
        "it as `*const` when no copy is needed.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "large-value-parameter",
    .severity = .warning,
    .summary = "Pass parameters over 16 bytes as `*const`",
    .url = "",
};

const align_bytes_max: u32 = 4_096;
const byte_limit: u32 = 16;
const environment_frame_max: u16 = 32;
const environment_none: u16 = 0;
const error_set_bits: u32 = error_set_bytes * 8;
const error_set_bytes: u32 = 2;
const eval_stack_max: u32 = 64;
const eval_steps_max: u32 = 128;
const eval_value_max: u64 = std.math.maxInt(u32);
const exempt_function_max: u32 = 512;
const generic_parameter_max: u32 = 8;
const node_none: u32 = std.math.maxInt(u32);
const parent_walk_max: u32 = 256;
const pointer_bits: u32 = pointer_bytes * 8;
const pointer_bytes: u32 = 8;
const resolve_depth_max: u32 = 16;
const resolve_steps_max: u32 = 24;
const size_stack_max: u32 = 128;
const size_steps_max: u32 = 4_096;
const size_value_max: u64 = std.math.maxInt(u32);
const slice_bytes: u32 = 16;

const callback_type_names = [_][]const u8{
    "PriorityDequeue",
    "PriorityQueue",
    "Treap",
};

const hash_context_methods = [_][]const u8{
    "eql",
    "hash",
};

const hash_map_names = [_][]const u8{
    "ArrayHashMap",
    "ArrayHashMapUnmanaged",
    "HashMap",
    "HashMapUnmanaged",
};

const memory_sort_names = [_][]const u8{
    "sort",
    "sortContext",
    "sortUnstable",
};

const sort_context_methods = [_][]const u8{
    "lessThan",
    "swap",
};

const sort_names = [_][]const u8{
    "argMax",
    "argMin",
    "binarySearch",
    "block",
    "equalRange",
    "heap",
    "insertion",
    "isSorted",
    "lowerBound",
    "max",
    "min",
    "partitionPoint",
    "pdq",
    "upperBound",
};

comptime {
    assert(byte_limit == 16);
    assert(eval_value_max == size_value_max);
    assert(pointer_bits == 64);
    assert(pointer_bytes * 2 == slice_bytes);
    assert(resolve_depth_max < resolve_steps_max);
    assert(resolve_depth_max * 4 <= size_stack_max);
}

fn bind_generic_parameters(
    context: *const Context,
    proto: ZigView,
    call: scylla.zig.Call,
    options: struct { close: u32, open: u32 },
    caller_environment: u16,
    frame: *EnvFrame,
) void {
    assert(options.open < options.close);
    assert(proto.index() < context.front.node_count());
    assert(call.view.index() < context.front.node_count());
    assert(caller_environment <= environment_frame_max);
    assert(frame.binding_count <= generic_parameter_max);

    var arguments = call.arguments();
    var positions = proto.positions();
    var identifier_previous: ?u32 = null;
    var name_position: ?u32 = null;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (position <= options.open) continue;

        const kind = proto.token_kind(position);

        switch (kind) {
            .comment, .doc_comment => continue,
            else => {},
        }

        const ends_parameter = position == options.close or kind == .comma;

        if (ends_parameter) {
            if (name_position) |slot_name| {
                const argument = arguments.next() orelse break;

                record_generic_binding(
                    context,
                    proto,
                    .{ .argument_node = argument.index(), .name_position = slot_name },
                    caller_environment,
                    frame,
                );
            } else {
                _ = arguments.next() orelse break;
            }

            if (position == options.close) break;

            identifier_previous = null;
            name_position = null;

            continue;
        }

        if (kind == .identifier) identifier_previous = position;

        if (kind == .colon) {
            name_position = name_position orelse identifier_previous;
        }
    }
}

fn record_generic_binding(
    context: *const Context,
    proto: ZigView,
    options: struct { argument_node: u32, name_position: u32 },
    caller_environment: u16,
    frame: *EnvFrame,
) void {
    assert(options.argument_node < context.front.node_count());
    assert(proto.index() < context.front.node_count());
    assert(options.name_position < proto.token_end());
    assert(caller_environment <= environment_frame_max);
    assert(frame.binding_count <= generic_parameter_max);

    if (frame.binding_count >= generic_parameter_max) return;

    const token = proto.token_at(options.name_position);
    const name = token.text(context.source);
    if (name.len == 0) return;
    if (std.mem.eql(u8, name, "_")) return;

    frame.bindings[frame.binding_count] = .{
        .argument_environment = caller_environment,
        .argument_node = options.argument_node,
        .parameter_name = name,
        .parameter_offset = token.span().offset,
    };
    frame.binding_count += 1;
}

fn container_field_type(view: ZigView, need_colon: bool) ?u32 {
    assert(view.index() < view.tree.count());

    if (view.kind() != .container_field) return null;
    if (view.holds(.comptime_keyword)) return null;

    if (need_colon) {
        if (!view.holds(.colon)) return null;
    }

    const field = view.as_field() orelse return null;
    const field_type = field.type_of() orelse return null;

    assert(field_type.index() < view.tree.count());

    return field_type.index();
}

pub fn run(context: *const Context, sink: *Sink) void {
    if (context.front.language != .zig) return;

    assert(context.source.len <= std.math.maxInt(u32));

    var exempt: ExemptFunctions = .{ .count = 0, .fixed = undefined, .nodes = undefined };

    collect_exempt_functions(context, &exempt);

    assert(exempt.count <= exempt_function_max);

    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const view = functions.next() orelse break;

        assert(view.category() == .function);

        if (view.zig.kind() != .fn_decl) continue;
        if (is_foreign_signature(context, view.index())) continue;

        const fixed = exempt.fixed_of(view.index());
        if (fixed == .every) continue;

        check_function_parameters(context, view.index(), fixed, sink);
    }
}

fn collect_exempt_functions(context: *const Context, exempt: *ExemptFunctions) void {
    assert(context.front.language == .zig);
    assert(exempt.count == 0);

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;
        if (view.zig.kind() != .call) continue;

        const call = view.zig.as_call() orelse continue;
        const callee = call.callee() orelse continue;
        const sort_kind = sort_call_kind(context, callee.index());

        if (sort_kind != .none) {
            exempt_sort_arguments(context, view.index(), sort_kind, exempt);

            continue;
        }

        if (is_hash_map_call(context, callee.index())) {
            exempt_hash_map_context(context, view.index(), exempt);
        }
    }
}

fn sort_call_kind(context: *const Context, callee_node: u32) SortCallKind {
    assert(callee_node < context.front.node_count());
    assert(context.front.language == .zig);

    const direct = context.view(callee_node).zig;

    if (direct.kind() == .identifier_node) {
        if (name_in(&callback_type_names, direct.text(context.source))) return .comparator;
    }

    const target = resolve_const_alias(context, callee_node);
    const view = context.view(target).zig;

    if (view.kind() == .identifier_node) {
        if (name_in(&callback_type_names, view.text(context.source))) return .comparator;
        return .none;
    }

    if (view.kind() != .field_access) return .none;

    const base = view.child_first() orelse return .none;
    const member = field_member_name(context, target) orelse return .none;
    if (name_in(&callback_type_names, member)) return .comparator;

    if (name_in(&memory_sort_names, member)) {
        if (!qualifier_ends_with(context, base.index(), "mem")) return .none;
        if (std.mem.eql(u8, member, "sortContext")) return .sort_context;
        return .comparator;
    }

    if (name_in(&sort_names, member)) {
        if (qualifier_ends_with(context, base.index(), "sort")) return .comparator;
    }

    if (std.mem.eql(u8, member, "Alt")) {
        if (qualifier_ends_with(context, base.index(), "fmt")) return .comparator;
    }

    return .none;
}

fn is_hash_map_call(context: *const Context, callee_node: u32) bool {
    assert(callee_node < context.front.node_count());
    assert(context.front.language == .zig);

    const direct = context.view(callee_node).zig;

    if (direct.kind() == .identifier_node) {
        if (name_in(&hash_map_names, direct.text(context.source))) return true;
    }

    const target = resolve_const_alias(context, callee_node);
    const view = context.view(target).zig;

    if (view.kind() == .identifier_node) {
        return name_in(&hash_map_names, view.text(context.source));
    }

    if (view.kind() != .field_access) return false;

    const member = field_member_name(context, target) orelse return false;
    if (name_in(&hash_map_names, member)) return true;
    if (!std.mem.eql(u8, member, "Custom")) return false;

    const base = view.child_first() orelse return false;
    return qualifier_ends_with(context, base.index(), "array_hash_map");
}

fn qualifier_ends_with(context: *const Context, base_node: u32, expected: []const u8) bool {
    assert(base_node < context.front.node_count());
    assert(expected.len > 0);

    const direct = context.view(base_node).zig;

    if (direct.kind() == .identifier_node) {
        if (std.mem.eql(u8, direct.text(context.source), expected)) return true;
    }

    if (direct.kind() == .field_access) {
        const member = field_member_name(context, base_node) orelse return false;
        if (std.mem.eql(u8, member, expected)) return true;
    }

    const target = resolve_const_alias(context, base_node);
    if (target == base_node) return false;

    const view = context.view(target).zig;

    if (view.kind() == .identifier_node) {
        return std.mem.eql(u8, view.text(context.source), expected);
    }

    if (view.kind() != .field_access) return false;

    const member = field_member_name(context, target) orelse return false;
    return std.mem.eql(u8, member, expected);
}

fn exempt_sort_arguments(
    context: *const Context,
    call_node: u32,
    kind: SortCallKind,
    exempt: *ExemptFunctions,
) void {
    assert(call_node < context.front.node_count());
    assert(kind != .none);

    const call = context.view(call_node).zig.as_call() orelse return;
    var arguments = call.arguments();

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;

        if (resolve_function(context, argument.index())) |fn_node| {
            exempt.add(fn_node, .every);
        }

        if (kind == .sort_context) {
            if (resolve_sort_context_container(context, argument.index())) |container| {
                exempt_container_methods(context, container, &sort_context_methods, exempt);
            }
        }
    }
}

fn exempt_hash_map_context(
    context: *const Context,
    call_node: u32,
    exempt: *ExemptFunctions,
) void {
    assert(call_node < context.front.node_count());
    assert(exempt.count <= exempt_function_max);

    const call = context.view(call_node).zig.as_call() orelse return;
    var arguments = call.arguments();

    _ = arguments.next() orelse return;
    _ = arguments.next() orelse return;

    const context_argument = arguments.next() orelse return;
    const container = resolve_container(context, context_argument.index()) orelse return;

    exempt_container_methods(context, container, &hash_context_methods, exempt);
}

fn exempt_container_methods(
    context: *const Context,
    container_node: u32,
    names: []const []const u8,
    exempt: *ExemptFunctions,
) void {
    assert(container_node < context.front.node_count());
    assert(names.len > 0);

    var functions = context.view(container_node).zig.children_of(.fn_decl);

    for (0..functions.remaining) |_| {
        const child = functions.next() orelse break;
        const function = child.as_function() orelse continue;
        const name_token = function.name_token() orelse continue;
        const name = child.token_at(name_token).text(context.source);

        if (name_in(names, name)) exempt.add(child.index(), .after_receiver);
    }
}

fn is_foreign_signature(context: *const Context, fn_node: u32) bool {
    assert(fn_node < context.front.node_count());

    const view = context.view(fn_node).zig;

    assert(view.kind() == .fn_decl);

    const function = view.as_function() orelse return false;
    const proto = function.prototype() orelse return false;

    if (proto.holds(.extern_keyword)) return true;
    if (proto.holds(.export_keyword)) return true;
    return proto.holds(.callconv_keyword);
}

fn check_function_parameters(
    context: *const Context,
    fn_node: u32,
    fixed: FixedParameters,
    sink: *Sink,
) void {
    assert(fn_node < context.front.node_count());
    assert(fixed != .every);

    const view = context.view(fn_node).zig;

    assert(view.kind() == .fn_decl);

    const function = view.as_function() orelse return;
    const proto = function.prototype() orelse return;
    const open = proto.token_first(.paren_open) orelse return;
    const close = proto.token_first(.paren_close) orelse return;
    if (open >= close) return;

    var positions = proto.positions();
    var children = proto.children();
    var child_next = children.next();
    var slot_start = open + 1;
    var is_comptime = false;
    var identifier_previous: ?u32 = null;
    var name_position: ?u32 = null;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (position <= open) continue;

        const kind = proto.token_kind(position);
        if (kind == .comment) continue;
        if (kind == .doc_comment) continue;

        const ends_slot = position == close or kind == .comma;

        if (ends_slot) {
            const slot: ParameterSlot = .{
                .is_comptime = is_comptime,
                .name_position = name_position,
                .proto_node = proto.index(),
                .slot_end = position,
                .slot_start = slot_start,
            };

            check_parameter_slot(context, &slot, &children, &child_next, sink);

            if (position == close) break;
            if (fixed == .after_receiver) break;

            slot_start = position + 1;
            is_comptime = false;
            identifier_previous = null;
            name_position = null;

            continue;
        }

        switch (kind) {
            .comptime_keyword => is_comptime = true,
            .identifier => identifier_previous = position,
            .colon => {
                if (name_position == null) name_position = identifier_previous;
            },
            else => {},
        }
    }
}

fn check_parameter_slot(
    context: *const Context,
    slot: *const ParameterSlot,
    children: *scylla.zig.Children,
    child_next: *?ZigView,
    sink: *Sink,
) void {
    assert(slot.proto_node < context.front.node_count());
    assert(slot.slot_start <= slot.slot_end);

    for (0..context.front.node_count()) |_| {
        const held = child_next.* orelse break;
        if (held.token_start() >= slot.slot_start) break;

        child_next.* = children.next();
    }

    if (slot.is_comptime) return;

    const name_position = slot.name_position orelse return;
    const proto = context.view(slot.proto_node).zig;
    const name_token = proto.token_at(name_position);
    const name_text = name_token.text(context.source);
    if (std.mem.eql(u8, name_text, "_")) return;

    const type_view = child_next.* orelse return;
    if (type_view.token_start() >= slot.slot_end) return;

    const size = type_size_bytes(context, type_view.index());
    if (size <= byte_limit) return;

    sink.report_formatted(
        name_token.span(),
        "parameter '{s}' is at least {d} bytes and passed by value; pass it as *const",
        .{ name_text, size },
    );
}

fn type_size_bytes(context: *const Context, type_node: u32) u32 {
    assert(type_node < context.front.node_count());
    assert(context.front.language == .zig);

    var machine: SizeMachine = undefined;

    return machine.compute(context, type_node);
}

fn eval_const_uint(
    context: *const Context,
    envs: *const EnvPool,
    expression_node: u32,
    environment: u16,
) ?u32 {
    assert(expression_node < context.front.node_count());
    assert(environment <= envs.count);
    assert(context.front.language == .zig);

    var machine: EvalMachine = undefined;

    return machine.evaluate(context, envs, expression_node, environment);
}

fn resolve_static_container(context: *const Context, start_node: u32) ?u32 {
    assert(start_node < context.front.node_count());
    assert(context.front.language == .zig);

    var segments: [resolve_depth_max][]const u8 = undefined;
    var segment_count: u32 = 0;
    var current = start_node;

    for (0..resolve_steps_max) |_| {
        const view = context.view(current).zig;

        switch (view.kind()) {
            .grouped_expression => {
                current = (view.child_first() orelse return null).index();
            },
            .field_access => {
                if (segment_count >= resolve_depth_max) return null;

                const member = field_member_name(context, current) orelse return null;

                segments[segment_count] = member;
                segment_count += 1;
                current = (view.child_first() orelse return null).index();
            },
            .identifier_node => {
                current = resolve_bound_const_value(context, current) orelse return null;
            },
            .builtin_call => {
                if (!is_builtin_named(context, current, "@This")) return null;

                current = enclosing_container(context, current);
            },
            .container_decl, .root, .tagged_union => {
                if (segment_count == 0) return current;

                segment_count -= 1;
                current = find_member_const_value(
                    context,
                    current,
                    segments[segment_count],
                ) orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn resolve_function(context: *const Context, expression_node: u32) ?u32 {
    assert(expression_node < context.front.node_count());
    assert(context.front.language == .zig);

    var current = expression_node;

    for (0..resolve_depth_max) |_| {
        const view = context.view(current).zig;

        switch (view.kind()) {
            .grouped_expression => {
                current = (view.child_first() orelse return null).index();
            },
            .identifier_node => {
                const target = lookup_binding(context, current) orelse return null;

                if (target.class == .function) {
                    if (target.node >= context.front.node_count()) return null;
                    if (context.view(target.node).zig.kind() != .fn_decl) return null;
                    return target.node;
                }

                if (target.class != .constant) return null;

                current = declaration_const_value(context, target.node) orelse return null;
            },
            .field_access => {
                const base = view.child_first() orelse return null;
                const member = field_member_name(context, current) orelse return null;
                const container = resolve_static_container(context, base.index()) orelse
                    return null;

                if (find_member_function(context, container, member)) |fn_node| return fn_node;

                current = find_member_const_value(context, container, member) orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn resolve_sort_context_container(context: *const Context, expression_node: u32) ?u32 {
    assert(expression_node < context.front.node_count());
    assert(context.front.language == .zig);

    var current = expression_node;

    for (0..resolve_depth_max) |_| {
        const view = context.view(current).zig;
        if (view.kind() != .grouped_expression) break;

        current = (view.child_first() orelse return null).index();
    }

    const view = context.view(current).zig;

    if (view.kind() == .struct_init) {
        const type_node = view.child_first() orelse return null;
        return resolve_container(context, type_node.index());
    }

    if (view.kind() == .identifier_node) {
        const target = lookup_binding(context, current) orelse return null;

        switch (target.class) {
            .constant, .local => {},
            else => return null,
        }

        if (target.node >= context.front.node_count()) return null;

        const declaration_view = context.view(target.node).zig;
        const declaration = declaration_view.as_declaration() orelse return null;

        if (declaration.type_of()) |type_view| {
            if (resolve_container(context, type_view.index())) |container| return container;
        }

        const value = declaration.value() orelse return null;

        if (value.kind() == .struct_init) {
            const type_node = value.child_first() orelse return null;
            return resolve_container(context, type_node.index());
        }

        return resolve_container(context, value.index());
    }

    return resolve_container(context, current);
}

fn resolve_container(context: *const Context, expression_node: u32) ?u32 {
    assert(expression_node < context.front.node_count());
    assert(context.front.language == .zig);

    const target = resolve_expression(context, expression_node) orelse return null;
    if (!is_container_node(context.view(target).zig.kind())) return null;
    return target;
}

fn resolve_expression(context: *const Context, start_node: u32) ?u32 {
    assert(start_node < context.front.node_count());
    assert(context.front.language == .zig);

    var segments: [resolve_depth_max][]const u8 = undefined;
    var segment_count: u32 = 0;
    var current = start_node;

    for (0..resolve_steps_max) |_| {
        const view = context.view(current).zig;

        switch (view.kind()) {
            .grouped_expression => {
                current = (view.child_first() orelse return null).index();
            },
            .field_access => {
                if (segment_count >= resolve_depth_max) return null;

                segments[segment_count] = field_member_name(context, current) orelse return null;
                segment_count += 1;
                current = (view.child_first() orelse return null).index();
            },
            .identifier_node => {
                if (resolve_bound_const_value(context, current)) |value| {
                    current = value;

                    continue;
                }

                if (segment_count > 0) return null;
                if (current != start_node) return current;
                return null;
            },
            .builtin_call => {
                if (!is_builtin_named(context, current, "@This")) {
                    return if (segment_count == 0) current else null;
                }

                current = enclosing_container(context, current);
            },
            .call => {
                if (returned_container_of_call(context, current)) |container| {
                    current = container;

                    continue;
                }

                return if (segment_count == 0) current else null;
            },
            .container_decl, .root, .tagged_union => {
                if (segment_count == 0) return current;

                segment_count -= 1;

                current = find_member_const_value(
                    context,
                    current,
                    segments[segment_count],
                ) orelse return null;
            },
            else => return if (segment_count == 0) current else null,
        }
    }

    return null;
}

fn resolve_const_alias(context: *const Context, start_node: u32) u32 {
    assert(start_node < context.front.node_count());
    assert(context.front.language == .zig);

    var current = start_node;

    for (0..resolve_depth_max) |_| {
        const view = context.view(current).zig;

        if (view.kind() == .grouped_expression) {
            current = (view.child_first() orelse return current).index();

            continue;
        }

        if (view.kind() != .identifier_node) return current;

        current = resolve_bound_const_value(context, current) orelse return current;
    }

    return current;
}

fn resolve_bound_const_value(context: *const Context, ident_node: u32) ?u32 {
    assert(ident_node < context.front.node_count());
    assert(context.front.language == .zig);

    const target = lookup_binding(context, ident_node) orelse return null;
    if (target.class != .constant) return null;
    return declaration_const_value(context, target.node);
}

fn declaration_const_value(context: *const Context, declaration_node: u32) ?u32 {
    assert(context.front.language == .zig);
    assert(declaration_node != node_none);

    if (declaration_node >= context.front.node_count()) return null;

    const view = context.view(declaration_node).zig;
    const declaration = view.as_declaration() orelse return null;
    if (declaration.is_mutable()) return null;

    const value = declaration.value() orelse return null;
    return value.index();
}

fn lookup_binding(context: *const Context, node: u32) ?BindingTarget {
    assert(node < context.front.node_count());
    assert(context.front.language == .zig);

    const view = context.view(node).zig;
    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(view.span()) orelse return null;
    const reference = bindings.reference_at(reference_index);

    const bound = switch (reference.resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    if (bound >= bindings.count()) return null;

    const held = bindings.at(bound);

    return .{ .class = held.class, .name_offset = held.name.offset, .node = held.node };
}

fn enclosing_container(context: *const Context, node: u32) u32 {
    assert(node < context.front.node_count());
    assert(context.front.language == .zig);

    var current = context.view(node).zig.parent();

    for (0..parent_walk_max) |_| {
        const held = current orelse return 0;
        if (is_container_node(held.kind())) return held.index();

        current = held.parent();
    }

    return 0;
}

fn call_type_return(context: *const Context, call_node: u32) ?CallReturn {
    assert(call_node < context.front.node_count());
    assert(context.front.language == .zig);

    const call = context.view(call_node).zig.as_call() orelse return null;
    const callee = call.callee() orelse return null;
    const fn_node = resolve_function(context, callee.index()) orelse return null;
    const fn_view = context.view(fn_node).zig;
    if (fn_view.kind() != .fn_decl) return null;

    const function = fn_view.as_function() orelse return null;
    const body = function.body() orelse return null;
    const returns_type = fn_returns_type(context, fn_view);
    var returns = body.children_of(.@"return");

    for (0..returns.remaining) |_| {
        const statement = returns.next() orelse break;
        const returned = statement.child_first() orelse continue;

        if (is_container_node(returned.kind())) {
            return .{ .fn_node = fn_node, .returned_node = returned.index() };
        }

        if (returns_type) {
            return .{ .fn_node = fn_node, .returned_node = returned.index() };
        }

        if (returned.kind() == .identifier_node) {
            const value = resolve_bound_const_value(context, returned.index()) orelse continue;
            if (is_container_node(context.view(value).zig.kind())) {
                return .{ .fn_node = fn_node, .returned_node = value };
            }
        }
    }

    return null;
}

fn fn_returns_type(context: *const Context, fn_view: ZigView) bool {
    assert(fn_view.kind() == .fn_decl);
    assert(context.front.language == .zig);

    const function = fn_view.as_function() orelse return false;
    const proto = function.prototype() orelse return false;
    const close = proto.token_first(.paren_close) orelse return false;
    var children = proto.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() <= close) continue;
        if (child.kind() != .identifier_node) continue;
        if (std.mem.eql(u8, child.text(context.source), "type")) return true;
    }

    return false;
}

fn returned_container_of_call(context: *const Context, call_node: u32) ?u32 {
    assert(call_node < context.front.node_count());
    assert(context.front.language == .zig);

    const target = call_type_return(context, call_node) orelse return null;
    if (is_container_node(context.view(target.returned_node).zig.kind())) {
        return target.returned_node;
    }

    return null;
}

fn find_member_const_value(
    context: *const Context,
    container_node: u32,
    member_name: []const u8,
) ?u32 {
    assert(container_node < context.front.node_count());
    assert(member_name.len > 0);

    var declarations = context.view(container_node).zig.children_of(.var_decl);

    for (0..declarations.remaining) |_| {
        const child = declarations.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        if (declaration.is_mutable()) continue;

        const name_token = declaration.name_token() orelse continue;
        const name = child.token_at(name_token).text(context.source);
        if (!std.mem.eql(u8, name, member_name)) continue;

        const value = declaration.value() orelse return null;
        return value.index();
    }

    return null;
}

fn find_member_function(
    context: *const Context,
    container_node: u32,
    member_name: []const u8,
) ?u32 {
    assert(container_node < context.front.node_count());
    assert(member_name.len > 0);

    var functions = context.view(container_node).zig.children_of(.fn_decl);

    for (0..functions.remaining) |_| {
        const child = functions.next() orelse break;
        const function = child.as_function() orelse continue;
        const name_token = function.name_token() orelse continue;
        const name = child.token_at(name_token).text(context.source);

        if (std.mem.eql(u8, name, member_name)) return child.index();
    }

    return null;
}

fn field_member_name(context: *const Context, access_node: u32) ?[]const u8 {
    assert(access_node < context.front.node_count());

    const view = context.view(access_node).zig;

    assert(view.kind() == .field_access);

    const token = view.token_first(.identifier) orelse return null;
    const text = view.token_at(token).text(context.source);
    if (text.len == 0) return null;
    return text;
}

fn is_builtin_named(context: *const Context, builtin_node: u32, expected: []const u8) bool {
    assert(builtin_node < context.front.node_count());
    assert(expected.len > 0);

    const view = context.view(builtin_node).zig;
    if (view.kind() != .builtin_call) return false;

    const token = view.token_first(.builtin) orelse return false;
    return std.mem.eql(u8, view.token_at(token).text(context.source), expected);
}

fn classify_container(context: *const Context, container_node: u32) ContainerKind {
    assert(container_node < context.front.node_count());

    const view = context.view(container_node).zig;

    assert(is_container_node(view.kind()));

    if (view.kind() == .root) return .normal_struct;
    if (view.kind() == .tagged_union) return .normal_union;
    if (view.holds(.enum_keyword)) return .@"enum";
    if (view.holds(.opaque_keyword)) return .@"opaque";

    if (view.holds(.union_keyword)) {
        return if (view.holds(.packed_keyword)) .packed_union else .normal_union;
    }

    if (view.holds(.struct_keyword)) {
        if (view.holds(.packed_keyword)) return .packed_struct;
        if (view.holds(.extern_keyword)) return .extern_struct;
        return .normal_struct;
    }

    return .@"opaque";
}

fn container_backing_type(context: *const Context, container_node: u32) ?u32 {
    assert(container_node < context.front.node_count());
    assert(context.front.language == .zig);

    const view = context.view(container_node).zig;
    const brace = view.token_first(.brace_open) orelse return null;
    const open = view.token_first(.paren_open) orelse return null;
    if (open >= brace) return null;

    var children = view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() <= open) continue;
        if (child.token_start() >= brace) break;
        return child.index();
    }

    return null;
}

fn optional_child_has_niche(
    context: *const Context,
    machine: *SizeMachine,
    child_node: u32,
    environment: u16,
) bool {
    assert(child_node < context.front.node_count());
    assert(environment <= machine.envs.count);
    assert(context.front.language == .zig);

    const resolved = machine.resolve_expression_in_environment(context, child_node, environment);
    const target = if (resolved) |entry| entry.node else child_node;

    assert(target < context.front.node_count());

    const view = context.view(target).zig;

    return switch (view.kind()) {
        .error_set_decl, .merge_error_sets => true,
        .ptr_type => pointer_type_has_niche(context, target),
        .identifier_node => std.mem.eql(u8, view.text(context.source), "anyerror"),
        else => false,
    };
}

fn pointer_type_has_niche(context: *const Context, pointer_node: u32) bool {
    assert(pointer_node < context.front.node_count());

    const view = context.view(pointer_node).zig;

    assert(view.kind() == .ptr_type);

    if (view.holds(.allowzero_keyword)) return false;

    var positions = view.positions();
    var saw_bracket = false;
    var saw_star = false;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const kind = view.token_kind(position);
        if (kind == .comment) continue;
        if (kind == .doc_comment) continue;

        if (!saw_bracket) {
            if (kind != .bracket_open) return true;

            saw_bracket = true;

            continue;
        }

        if (!saw_star) {
            if (kind != .star) return true;

            saw_star = true;

            continue;
        }

        if (kind == .identifier) {
            if (std.mem.eql(u8, view.token_at(position).text(context.source), "c")) return false;
        }

        return true;
    }

    return true;
}

fn field_explicit_align(
    context: *const Context,
    envs: *const EnvPool,
    field_view: ZigView,
    environment: u16,
) ?u32 {
    assert(field_view.kind() == .container_field);
    assert(environment <= envs.count);

    const align_position = field_view.token_first(.align_keyword) orelse return null;
    const equal_position = field_view.token_first(.equal);
    var children = field_view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() <= align_position) continue;

        if (equal_position) |equals| {
            if (child.token_start() >= equals) break;
        }

        const evaluated = eval_const_uint(context, envs, child.index(), environment) orelse
            return 1;

        if (evaluated == 0) return 1;
        if (evaluated > align_bytes_max) return align_bytes_max;
        if (!std.math.isPowerOfTwo(evaluated)) return 1;
        return evaluated;
    }

    return 1;
}

fn union_is_tagged(context: *const Context, container_node: u32) bool {
    assert(container_node < context.front.node_count());
    assert(context.front.language == .zig);

    const view = context.view(container_node).zig;
    if (view.kind() == .tagged_union) return true;
    if (view.kind() != .container_decl) return false;
    if (!view.holds(.union_keyword)) return false;
    if (view.holds(.packed_keyword)) return false;
    if (view.holds(.extern_keyword)) return false;

    const brace = view.token_first(.brace_open) orelse return false;
    const open = view.token_first(.paren_open) orelse return false;
    return open < brace;
}

fn container_field_count(context: *const Context, container_node: u32) u32 {
    assert(container_node < context.front.node_count());
    assert(context.front.language == .zig);

    var fields = context.view(container_node).zig.children_of(.container_field);
    var count: u32 = 0;

    for (0..fields.remaining) |_| {
        _ = fields.next() orelse break;
        count += 1;
    }

    assert(count <= context.front.node_count());

    return count;
}

fn pointer_type_is_slice(context: *const Context, pointer_node: u32) bool {
    assert(pointer_node < context.front.node_count());

    const view = context.view(pointer_node).zig;

    assert(view.kind() == .ptr_type);

    var positions = view.positions();
    var saw_bracket = false;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const kind = view.token_kind(position);
        if (kind == .comment) continue;
        if (kind == .doc_comment) continue;

        if (!saw_bracket) {
            if (kind == .star) return false;
            if (kind != .bracket_open) return false;

            saw_bracket = true;

            continue;
        }

        return kind != .star;
    }

    return false;
}

fn is_container_node(kind: ZigKind) bool {
    assert(kind.is_node());

    const held = switch (kind) {
        .container_decl, .root, .tagged_union => true,
        else => false,
    };

    if (held) assert(kind != .error_node);

    return held;
}

fn name_in(names: []const []const u8, candidate: []const u8) bool {
    assert(names.len > 0);
    assert(candidate.len <= std.math.maxInt(u32));

    for (names) |name| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }

    return false;
}

fn apply_binary_uint(operator: ZigKind, options: struct { left: u64, right: u64 }) ?u64 {
    assert(operator.is_node());
    assert(options.left <= eval_value_max);
    assert(options.right <= eval_value_max);

    const wide: ?u64 = switch (operator) {
        .add => options.left + options.right,
        .sub => if (options.left >= options.right) options.left - options.right else null,
        .mul => options.left * options.right,
        .div => if (options.right == 0) null else @divTrunc(options.left, options.right),
        .mod => if (options.right == 0) null else @rem(options.left, options.right),
        .bit_and => options.left & options.right,
        .bit_or => options.left | options.right,
        .bit_xor => options.left ^ options.right,
        .shl => if (options.right < 32) options.left << @as(u5, @intCast(options.right)) else null,
        .shr => if (options.right < 32) options.left >> @as(u5, @intCast(options.right)) else 0,
        else => null,
    };

    const result = wide orelse return null;
    if (result > eval_value_max) return null;

    assert(result <= eval_value_max);

    return result;
}

fn parse_uint_literal(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return null;

    var base: u32 = 10;
    var digits_slice = text;

    if (text.len >= 2) {
        if (text[0] == '0') {
            switch (text[1]) {
                'x' => {
                    base = 16;
                    digits_slice = text[2..];
                },
                'b' => {
                    base = 2;
                    digits_slice = text[2..];
                },
                'o' => {
                    base = 8;
                    digits_slice = text[2..];
                },
                else => {},
            }
        }
    }

    assert(digits_slice.len <= text.len);

    var total: u32 = 0;
    var digits: u32 = 0;

    for (digits_slice) |byte| {
        if (byte == '_') continue;

        const digit = parse_digit(byte, base) orelse return null;

        total = std.math.mul(u32, total, base) catch |err| switch (err) {
            error.Overflow => return null,
        };

        total = std.math.add(u32, total, digit) catch |err| switch (err) {
            error.Overflow => return null,
        };

        digits += 1;
    }

    if (digits == 0) return null;
    if (digits == 1) assert(total < base);

    return total;
}

fn parse_digit(byte: u8, base: u32) ?u32 {
    assert(base >= 2);
    assert(base <= 16);

    if (byte < '0') return null;
    if (byte > 'f') return null;

    const digit: u32 = switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => return null,
    };

    assert(digit < 16);

    if (digit >= base) return null;
    return digit;
}

fn primitive_layout(text: []const u8, unit: SizeUnit) ?Layout {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const bits = primitive_bits(text) orelse return null;
    if (bits == 0) return .zero;

    const layout: Layout = switch (unit) {
        .bits => .{ .align_bytes = 1, .size = bits },
        .bytes => int_abi_layout(bits),
    };

    assert(layout.size >= 1);
    assert(layout.size <= size_value_max);

    return layout;
}

fn primitive_bits(text: []const u8) ?u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "bool")) return 1;
    if (std.mem.eql(u8, text, "void")) return 0;
    if (std.mem.eql(u8, text, "usize")) return pointer_bits;
    if (std.mem.eql(u8, text, "isize")) return pointer_bits;
    if (std.mem.eql(u8, text, "anyerror")) return error_set_bits;
    if (c_primitive_bits(text)) |bits| return bits;
    if (std.mem.eql(u8, text, "f16")) return 16;
    if (std.mem.eql(u8, text, "f32")) return 32;
    if (std.mem.eql(u8, text, "f64")) return 64;
    if (std.mem.eql(u8, text, "f80")) return 80;
    if (std.mem.eql(u8, text, "f128")) return 128;
    if (text.len < 2) return null;

    switch (text[0]) {
        'i', 'u' => {},
        else => return null,
    }

    if (text.len > 2) {
        if (text[1] == '0') return null;
    }

    for (text[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }

    const bits = std.fmt.parseInt(u16, text[1..], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    if (text.len > 2) assert(bits >= 10);

    return bits;
}

fn c_primitive_bits(text: []const u8) ?u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return null;
    if (text[0] != 'c') return null;
    if (text[1] != '_') return null;
    if (std.mem.eql(u8, text, "c_char")) return 8;
    if (std.mem.eql(u8, text, "c_short")) return 16;
    if (std.mem.eql(u8, text, "c_ushort")) return 16;
    if (std.mem.eql(u8, text, "c_int")) return 32;
    if (std.mem.eql(u8, text, "c_uint")) return 32;
    if (std.mem.eql(u8, text, "c_long")) return 32;
    if (std.mem.eql(u8, text, "c_ulong")) return 32;
    if (std.mem.eql(u8, text, "c_longlong")) return 64;
    if (std.mem.eql(u8, text, "c_ulonglong")) return 64;
    if (std.mem.eql(u8, text, "c_longdouble")) return 64;
    return null;
}

fn int_abi_layout(bits: u64) Layout {
    assert(bits <= size_value_max);

    if (bits == 0) return .zero;
    if (bits <= 8) return .{ .align_bytes = 1, .size = 1 };
    if (bits <= 16) return .{ .align_bytes = 2, .size = 2 };
    if (bits <= 32) return .{ .align_bytes = 4, .size = 4 };
    if (bits <= 64) return .{ .align_bytes = 8, .size = 8 };
    if (bits <= 128) return .{ .align_bytes = 16, .size = 16 };

    const bytes = bits_to_bytes(bits);

    assert(bytes > 16);

    return .{ .align_bytes = 16, .size = align_up(bytes, 16) };
}

fn align_up(value: u64, align_bytes: u32) u64 {
    assert(value <= size_value_max);
    assert(align_bytes >= 1);
    assert(std.math.isPowerOfTwo(align_bytes));

    if (align_bytes == 1) return value;

    const mask: u64 = @as(u64, align_bytes) - 1;
    const aligned = (value + mask) & ~mask;

    return @min(aligned, size_value_max);
}

fn bits_to_bytes(bits: u64) u64 {
    assert(bits <= size_value_max);

    if (bits == 0) return 0;

    const bytes = @divTrunc(bits - 1, 8) + 1;

    assert(bytes >= 1);
    assert(bytes * 8 >= bits);
    assert((bytes - 1) * 8 < bits);

    return bytes;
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

test "a zig struct or array parameter over 16 bytes by value is reported" {
    const source = "const Header = struct {\n    checksum: u128,\n    cluster: u128,\n" ++
        "    size: u32,\n};\n\nconst Pair = struct {\n    first: []const u8,\n" ++
        "    second: []const u8,\n};\n\nfn size_of(header: Header) u32 {\n" ++
        "    return header.size;\n}\n\nfn hash_of(pair: Pair) usize {\n" ++
        "    return pair.first.len + pair.second.len;\n}\n\n" ++
        "fn consume(buffer: [4096]u8) u8 {\n    return buffer[0];\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 12, 12 },
        .{ 16, 12 },
        .{ 20, 12 },
    });
}

test "a zig pointer, slice, comptime, extern, or small struct parameter is quiet" {
    const source = "const Header = struct {\n    checksum: u128,\n    cluster: u128,\n" ++
        "    size: u32,\n};\n\nconst Small = struct {\n    a: u64,\n    b: u64,\n};\n\n" ++
        "fn by_pointer(header: *const Header) u32 {\n    return header.size;\n}\n\n" ++
        "fn small_value(small: Small, slice: []const u8, word: u128) usize {\n" ++
        "    return small.a + slice.len + @as(usize, @truncate(word));\n}\n\n" ++
        "fn compile_time(comptime header: Header) u32 {\n    return header.size;\n}\n\n" ++
        "extern fn foreign(header: Header) u32;\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a packed struct within 16 bytes by backing integer or bit width is quiet" {
    const source =
        \\const Flags = packed struct(u32) {
        \\    b0: bool, b1: bool, b2: bool, b3: bool, b4: bool,
        \\    b5: bool, b6: bool, b7: bool, b8: bool, b9: bool,
        \\    b10: bool, b11: bool, b12: bool, b13: bool, b14: bool,
        \\    b15: bool, b16: bool, b17: bool, b18: bool, b19: bool,
        \\    rest: u12,
        \\};
        \\const Wide = packed struct(u128) {
        \\    a: u64, b: u32, c: u16, d: u8, e: u7, f: bool,
        \\};
        \\const Byte = packed struct(u8) {
        \\    a: bool, b: bool, c: bool, d: bool, e: bool, f: bool, g: bool, h: bool,
        \\};
        \\const Word = packed struct(u32) { a: Byte, b: Byte, c: Byte, d: Byte };
        \\const ImplicitWord = packed struct { a: Byte, b: Byte, c: Byte, d: Byte };
        \\const Mode = enum { a, b, c, d };
        \\const ImplicitEnum = packed struct { m: Mode, n: enum(u2) { x, y }, a: u64, b: u60 };
        \\const SmallHolder = struct { flags: Flags, value: u64 };
        \\fn read_all(
        \\    flags: Flags,
        \\    wide: Wide,
        \\    word: Word,
        \\    implicit_word: ImplicitWord,
        \\    implicit_enum: ImplicitEnum,
        \\    holder: SmallHolder,
        \\) bool {
        \\    _ = .{ wide, word, implicit_word, implicit_enum, holder };
        \\    return flags.b0;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "a packed struct exceeding 16 bytes reports" {
    const source =
        \\const Huge = packed struct(u256) {
        \\    a: u128,
        \\    b: u128,
        \\};
        \\const OverBits = packed struct {
        \\    a: u64,
        \\    b: u64,
        \\    flag: bool,
        \\};
        \\const Mode = enum(u2) { a, b, c, d };
        \\const OverEnum = packed struct {
        \\    mode: Mode,
        \\    a: u64,
        \\    b: u64,
        \\};
        \\const Flags = packed struct(u32) { raw: u32 };
        \\const BigHolder = struct { flags: Flags, a: u64, b: u64 };
        \\fn take_huge(huge: Huge) u128 {
        \\    return huge.a;
        \\}
        \\fn take_over(over: OverBits) u64 {
        \\    return over.a;
        \\}
        \\fn take_enum(packed_enum: OverEnum) u64 {
        \\    return packed_enum.a;
        \\}
        \\fn take_holder(holder: BigHolder) u64 {
        \\    return holder.a;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 18, 14 },
        .{ 21, 14 },
        .{ 24, 14 },
        .{ 27, 16 },
    });
}

test "scoped type and constant declarations do not leak across sibling containers" {
    const source =
        \\const ext = @import("ext.zig");
        \\const First = struct {
        \\    const Options = struct { a: u64, b: u64, c: u64 };
        \\    const Kind = struct { a: u64, b: u64, c: u64 };
        \\    const Secret = struct { a: u64, b: u64, c: u64 };
        \\    const count = 64;
        \\};
        \\const Second = struct {
        \\    const Options = struct { small: u8 };
        \\    const Kind = enum { open, closed };
        \\    const Secret = ext.Secret;
        \\    const count = 2;
        \\    fn run(options: Options, kind: Kind, items: [count]u64) u64 {
        \\        _ = .{ options, kind };
        \\        return items[0];
        \\    }
        \\    fn unseen(secret: Secret, comptime Local: type, local: Local) void {
        \\        _ = .{ secret, local };
        \\    }
        \\};
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "inner large declarations shadow sibling small ones and outer declarations remain visible" {
    const source =
        \\const Outer = struct { a: u64, b: u64, c: u64 };
        \\const First = struct {
        \\    const Options = struct { small: u8 };
        \\    const count = 2;
        \\};
        \\const Second = struct {
        \\    const Options = struct { a: u64, b: u64, c: u64 };
        \\    const count = 4;
        \\    fn run(options: Options, items: [count]u64, outer: Outer) u64 {
        \\        return options.a + items[0] + outer.a;
        \\    }
        \\};
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 9, 12 },
        .{ 9, 30 },
        .{ 9, 49 },
    });
}

test "standard library sort and search comparators are exempt" {
    const source =
        \\const std = @import("std");
        \\const mem = std.mem;
        \\const sort = std.sort;
        \\const Row = struct {
        \\    a: u64,
        \\    b: u64,
        \\    c: u64,
        \\    fn less_method(_: void, left: Row, right: Row) bool {
        \\        return left.a < right.a;
        \\    }
        \\};
        \\fn row_less(_: void, left: Row, right: Row) bool {
        \\    return left.a < right.a;
        \\}
        \\fn row_unstable(_: void, left: Row, right: Row) bool {
        \\    return left.a < right.a;
        \\}
        \\fn row_pdq(_: void, left: Row, right: Row) bool {
        \\    return left.a < right.a;
        \\}
        \\fn row_ins(_: void, left: Row, right: Row) bool {
        \\    return left.a < right.a;
        \\}
        \\fn row_heap(_: void, left: Row, right: Row) bool {
        \\    return left.a < right.a;
        \\}
        \\fn row_block(_: void, left: Row, right: Row) bool {
        \\    return left.a < right.a;
        \\}
        \\fn row_search(ctx: Row, item: Row) std.math.Order {
        \\    return std.math.order(ctx.a, item.a);
        \\}
        \\fn row_part(ctx: Row, item: Row) bool {
        \\    return item.a < ctx.a;
        \\}
        \\const SortCtx = struct {
        \\    a: u64,
        \\    b: u64,
        \\    c: u64,
        \\    pub fn lessThan(ctx: SortCtx, left: usize, right: usize) bool {
        \\        return ctx.a + left < ctx.b + right;
        \\    }
        \\    pub fn swap(ctx: SortCtx, left: usize, right: usize) void {
        \\        _ = .{ ctx, left, right };
        \\    }
        \\};
        \\fn drive(rows: []Row, key: *const Row) void {
        \\    std.mem.sort(Row, rows, {}, row_less);
        \\    std.mem.sort(Row, rows, {}, Row.less_method);
        \\    mem.sortUnstable(Row, rows, {}, row_unstable);
        \\    std.sort.pdq(Row, rows, {}, row_pdq);
        \\    std.sort.insertion(Row, rows, {}, row_ins);
        \\    std.sort.heap(Row, rows, {}, row_heap);
        \\    std.sort.block(Row, rows, {}, row_block);
        \\    _ = sort.binarySearch(Row, rows, key.*, row_search);
        \\    _ = std.sort.lowerBound(Row, rows, key.*, row_search);
        \\    _ = std.sort.upperBound(Row, rows, key.*, row_search);
        \\    _ = std.sort.equalRange(Row, rows, key.*, row_search);
        \\    _ = std.sort.partitionPoint(Row, rows, key.*, row_part);
        \\    std.mem.sortContext(0, rows.len, SortCtx{ .a = 0, .b = 1, .c = 2 });
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 40, 21 },
        .{ 43, 17 },
    });
}

test "hash map context hash and eql methods are exempt while other functions still report" {
    const source =
        \\const std = @import("std");
        \\const HashMapUnmanaged = std.HashMapUnmanaged;
        \\const Key = struct { a: u64, b: u64, c: u64 };
        \\const KeyCtx = struct {
        \\    pub fn hash(_: KeyCtx, key: Key) u64 {
        \\        return key.a;
        \\    }
        \\    pub fn eql(_: KeyCtx, left: Key, right: Key) bool {
        \\        return left.a == right.a;
        \\    }
        \\    pub fn helper(_: KeyCtx, key: Key) u64 {
        \\        return key.b;
        \\    }
        \\};
        \\const ManagedCtx = struct {
        \\    pub fn hash(_: ManagedCtx, key: Key) u64 {
        \\        return key.a;
        \\    }
        \\    pub fn eql(_: ManagedCtx, left: Key, right: Key) bool {
        \\        return left.a == right.a;
        \\    }
        \\};
        \\const ArrayCtx = struct {
        \\    pub fn hash(_: ArrayCtx, key: Key) u32 {
        \\        return @truncate(key.a);
        \\    }
        \\    pub fn eql(_: ArrayCtx, left: Key, right: Key, _: usize) bool {
        \\        return left.a == right.a;
        \\    }
        \\};
        \\const ArrayManagedCtx = struct {
        \\    pub fn hash(_: ArrayManagedCtx, key: Key) u32 {
        \\        return @truncate(key.a);
        \\    }
        \\    pub fn eql(_: ArrayManagedCtx, left: Key, right: Key, _: usize) bool {
        \\        return left.a == right.a;
        \\    }
        \\};
        \\const PlainCtx = struct {
        \\    pub fn hash(_: PlainCtx, key: Key) u64 {
        \\        return key.a;
        \\    }
        \\};
        \\const MapOne = std.HashMapUnmanaged(Key, u32, KeyCtx, 80);
        \\const MapTwo = HashMapUnmanaged(Key, u32, KeyCtx, 80);
        \\const MapThree = std.HashMap(Key, u32, ManagedCtx, 80);
        \\const MapFour = std.ArrayHashMapUnmanaged(Key, u32, ArrayCtx, true);
        \\const MapFive = std.ArrayHashMap(Key, u32, ArrayManagedCtx, true);
        \\fn unpassed(_: void, left: Key, right: Key) bool {
        \\    return left.a < right.a;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 11, 30 },
        .{ 40, 30 },
        .{ 49, 22 },
        .{ 49, 33 },
    });
}

test "self and this receivers report in structs and generic type functions" {
    const source = "const Row = struct {\n" ++
        "    a: u64,\n    b: u64,\n    c: u64,\n" ++
        "    const Self = " ++ "@This();\n" ++
        "    fn sum_self(self: Self) u64 {\n        return self.a;\n    }\n" ++
        "    fn sum_this(self: @This()) u64 {\n        return self.b;\n    }\n" ++
        "    fn by_ptr(self: *const Self) u64 {\n        return self.c;\n    }\n" ++
        "};\n" ++
        "fn RowType(comptime T: type) type {\n" ++
        "    return struct {\n" ++
        "        a: u64,\n        b: u64,\n        c: u64,\n        extra: T,\n" ++
        "        const Self = " ++ "@This();\n" ++
        "        fn sum_self(self: Self) u64 {\n            return self.a;\n        }\n" ++
        "        fn sum_this(self: @This()) u64 {\n            return self.b;\n        }\n" ++
        "    };\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 6, 17 },
        .{ 9, 17 },
        .{ 23, 21 },
        .{ 26, 21 },
    });
}

test "file-as-struct receivers bound to this report when top-level fields exceed 16 bytes" {
    const source = "a: u64,\nb: u64,\nc: u64,\n" ++
        "const File = @This();\n" ++
        "fn sum_alias(file: File) u64 {\n    return file.a;\n}\n" ++
        "fn sum_direct(file: @This()) u64 {\n    return file.b;\n}\n" ++
        "fn by_ptr(file: *const File) u64 {\n    return file.c;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 5, 14 },
        .{ 8, 15 },
    });
}

test "tuples, inline containers, aliases, qualified names, arrays, and vectors report" {
    const source =
        \\const Row = struct { a: u64, b: u64, c: u64 };
        \\const Pair = Row;
        \\const Tuple = struct { u64, u64, u64 };
        \\const Table = struct {
        \\    const Entry = struct { a: u64, b: u64, c: u64 };
        \\};
        \\const count = 2;
        \\const big_count = 4;
        \\fn f_tuple(a: Tuple, b: struct { u64, u64, u64 }) u64 {
        \\    return a[0] + b[0];
        \\}
        \\fn f_inline(a: struct { a: u64, b: u64, c: u64 }, b: union { big: [3]u64, s: u8 }) u64 {
        \\    return a.a + b.big[0];
        \\}
        \\fn f_alias(a: Pair, b: Table.Entry) u64 {
        \\    return a.a + b.a;
        \\}
        \\fn f_arrays(a: [2][2]u64, b: [2][]const u8, c: @Vector(4, u64)) u64 {
        \\    return a[0][0] + b[0].len + c[0];
        \\}
        \\fn f_radix(a: [0x20]u8, b: [0b100000]u8, c: [0o40]u8, d: [0x1_0]u16) u64 {
        \\    return a[0] + b[0] + c[0] + d[0];
        \\}
        \\fn f_arith(a: [count + 1]u64, b: [count * 2]u64, c: [big_count - 1]u64) u64 {
        \\    return a[0] + b[0] + c[0];
        \\}
        \\fn f_extern_param(a: extern struct { x: u64, y: u64, z: u64 }) u64 {
        \\    return a.x;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 9, 12 },
        .{ 9, 22 },
        .{ 12, 13 },
        .{ 12, 51 },
        .{ 15, 12 },
        .{ 15, 21 },
        .{ 18, 13 },
        .{ 18, 27 },
        .{ 18, 45 },
        .{ 21, 12 },
        .{ 21, 25 },
        .{ 21, 42 },
        .{ 21, 55 },
        .{ 24, 12 },
        .{ 24, 31 },
        .{ 24, 50 },
        .{ 27, 19 },
    });
}

test "small tuples, inline containers, arrays, vectors, and callconv are quiet" {
    const source =
        \\const count = 2;
        \\fn small_types(
        \\    a: struct { u64, u64 },
        \\    b: struct { x: u64, y: u64 },
        \\    c: union { x: u64, y: u8 },
        \\    d: [2][2]u32,
        \\    e: [0x10]u8,
        \\    f: [0b10000]u8,
        \\    g: [0o20]u8,
        \\    h: [count - 1]u64,
        \\    i: [1][]const u8,
        \\    j: @Vector(2, u64),
        \\    k: @Vector(32, bool),
        \\) u64 {
        \\    _ = .{ b, c, d, e, f, g, h, i, j, k };
        \\    return a[0];
        \\}
        \\fn foreign_inline(a: struct { x: u64, y: u64, z: u64 }) callconv(.c) u64 {
        \\    return a.x;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "tagged unions, optionals, and error unions count their tag or flag byte" {
    const source =
        \\const Tag = enum { name, none };
        \\const Tagged = union(enum) { name: []const u8, none };
        \\const Explicit = union(Tag) { name: []const u8, none: void };
        \\const Pair = struct { first: ?u64, second: ?u64 };
        \\const NestedOpt = struct { a: ??*u8, b: ??*u8 };
        \\fn take_tagged(a: Tagged, b: Explicit) void {
        \\    _ = .{ a, b };
        \\}
        \\fn take_opt(a: ?u128, b: [2]?u64, c: Pair, d: NestedOpt) void {
        \\    _ = .{ a, b, c, d };
        \\}
        \\fn take_err(a: anyerror![2]u64, b: error{Fail}![]const u8) void {
        \\    _ = .{ a, b };
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 6, 16 },
        .{ 6, 27 },
        .{ 9, 13 },
        .{ 9, 23 },
        .{ 9, 35 },
        .{ 9, 44 },
        .{ 12, 13 },
        .{ 12, 33 },
    });
}

test "niche optionals, single-field or untagged unions, and small tagged unions stay quiet" {
    const source =
        \\const Slice = []const u8;
        \\const Ptr = *const u8;
        \\const Err = error{Fail};
        \\const Single = union(enum) { name: []const u8 };
        \\const Bare = union { name: []const u8, other: u64 };
        \\const Extern = extern union { name: []const u8, other: u64 };
        \\const SmallTagged = union(enum) { value: u64, none };
        \\const PtrPair = struct { a: ?*u8, b: ?Ptr };
        \\const ErrHolder = struct { a: [12]u8, b: ?Err, c: ?anyerror };
        \\fn take_quiet(
        \\    a: ?[]const u8,
        \\    b: ?Slice,
        \\    c: PtrPair,
        \\    d: Single,
        \\    e: Bare,
        \\    f: Extern,
        \\    g: SmallTagged,
        \\    h: ErrHolder,
        \\    i: anyerror!u64,
        \\) void {
        \\    _ = .{ a, b, c, d, e, f, g, h, i };
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "priority queue, treap, fmt alt, sort extrema, and custom array hash map are exempt" {
    const source =
        \\const std = @import("std");
        \\const sort = std.sort;
        \\const Alt = std.fmt.Alt;
        \\const CustomMap = std.array_hash_map.Custom;
        \\const PriorityQueue = std.PriorityQueue;
        \\const Row = struct { a: u64, b: u64, c: u64 };
        \\fn cmp_pq(_: void, a: Row, b: Row) std.math.Order {
        \\    return std.math.order(a.a, b.a);
        \\}
        \\fn cmp_pdq(_: void, a: Row, b: Row) std.math.Order {
        \\    return std.math.order(a.a, b.a);
        \\}
        \\fn cmp_treap(a: Row, b: Row) std.math.Order {
        \\    return std.math.order(a.a, b.a);
        \\}
        \\fn format_row(row: Row, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        \\    _ = writer;
        \\    _ = row.a;
        \\}
        \\fn format_row_direct(row: Row, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        \\    _ = writer;
        \\    _ = row.b;
        \\}
        \\fn less_min(_: void, a: Row, b: Row) bool {
        \\    return a.a < b.a;
        \\}
        \\fn less_max(_: void, a: Row, b: Row) bool {
        \\    return a.a < b.a;
        \\}
        \\fn less_argmin(_: void, a: Row, b: Row) bool {
        \\    return a.a < b.a;
        \\}
        \\fn less_argmax(_: void, a: Row, b: Row) bool {
        \\    return a.a < b.a;
        \\}
        \\fn less_sorted(_: void, a: Row, b: Row) bool {
        \\    return a.a < b.a;
        \\}
        \\const CustomCtx = struct {
        \\    pub fn hash(_: CustomCtx, key: Row) u32 {
        \\        return @truncate(key.a);
        \\    }
        \\    pub fn eql(_: CustomCtx, a: Row, b: Row, _: usize) bool {
        \\        return a.a == b.a;
        \\    }
        \\};
        \\const AliasCtx = struct {
        \\    pub fn hash(_: AliasCtx, key: Row) u32 {
        \\        return @truncate(key.b);
        \\    }
        \\    pub fn eql(_: AliasCtx, a: Row, b: Row, _: usize) bool {
        \\        return a.b == b.b;
        \\    }
        \\};
        \\const PQ = PriorityQueue(Row, void, cmp_pq);
        \\const PDQ = std.PriorityDequeue(Row, void, cmp_pdq);
        \\const Tree = std.Treap(Row, cmp_treap);
        \\const Map = std.array_hash_map.Custom(Row, u32, CustomCtx, true);
        \\const AliasMap = CustomMap(Row, u32, AliasCtx, false);
        \\fn display_alias(row: *const Row) Alt(Row, format_row) {
        \\    return .{ .data = row.* };
        \\}
        \\fn display_direct(row: *const Row) std.fmt.Alt(Row, format_row_direct) {
        \\    return .{ .data = row.* };
        \\}
        \\fn drive(rows: []const Row) void {
        \\    _ = std.sort.min(Row, rows, {}, less_min);
        \\    _ = std.sort.max(Row, rows, {}, less_max);
        \\    _ = sort.argMin(Row, rows, {}, less_argmin);
        \\    _ = sort.argMax(Row, rows, {}, less_argmax);
        \\    _ = std.sort.isSorted(Row, rows, {}, less_sorted);
        \\    _ = .{ PQ, PDQ, Tree, Map, AliasMap, display_alias, display_direct };
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "unrelated Custom and Alt calls do not exempt their callbacks or contexts" {
    const source =
        \\const other = @import("other.zig");
        \\const Row = struct { a: u64, b: u64, c: u64 };
        \\const OtherCtx = struct {
        \\    pub fn hash(_: OtherCtx, key: Row) u32 {
        \\        return @truncate(key.a);
        \\    }
        \\};
        \\fn not_fmt_alt(row: Row) void {
        \\    _ = row;
        \\}
        \\const Map = other.Custom(Row, u32, OtherCtx, true);
        \\const Fmt = other.Alt(Row, not_fmt_alt);
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 4, 30 },
        .{ 8, 16 },
    });
}

test "a generic type function binds its type arguments when sizing fields" {
    const direct =
        \\fn Triple(comptime T: type) type {
        \\    return struct { a: T, b: T, c: T };
        \\}
        \\fn take(value: Triple(u64)) u64 {
        \\    return value.a;
        \\}
        \\
    ;

    var direct_findings = try testing.analyze(@This(), .zig, direct);
    defer direct_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), direct_findings.count());
    try std.testing.expect(std.mem.find(u8, direct_findings.message(0), "24 bytes") != null);

    const aliased =
        \\fn Triple(comptime T: type) type {
        \\    return struct { a: T, b: T, c: T };
        \\}
        \\const Alias = Triple(u64);
        \\fn take(value: Alias) u64 {
        \\    return value.a;
        \\}
        \\
    ;

    var aliased_findings = try testing.analyze(@This(), .zig, aliased);
    defer aliased_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), aliased_findings.count());
    try std.testing.expect(std.mem.find(u8, aliased_findings.message(0), "24 bytes") != null);
}

test "composed generic type functions and safe small or external generics size cleanly" {
    const composed =
        \\const Help = struct { x: u64, y: u64 };
        \\fn Param(comptime T: type) type {
        \\    return struct { fixed: u64, value: T };
        \\}
        \\fn Pair(comptime A: type, comptime B: type) type {
        \\    return struct { first: A, second: B };
        \\}
        \\fn Inner(comptime T: type) type {
        \\    return struct { x: T, y: T };
        \\}
        \\fn Outer(comptime T: type) type {
        \\    return struct { head: T, tail: u64 };
        \\}
        \\fn Wrapper(comptime T: type) type {
        \\    return struct { inner: Inner(T), extra: u64 };
        \\}
        \\fn Fixed(comptime N: usize, comptime T: type) type {
        \\    return struct { items: [N]T };
        \\}
        \\fn take_all(
        \\    a: Param(Help),
        \\    b: Pair(u128, u64),
        \\    c: Outer(Inner(u64)),
        \\    d: Wrapper(u64),
        \\    e: Fixed(4, u64),
        \\) u64 {
        \\    return a.fixed + @as(u64, @truncate(b.first)) + c.tail + d.extra + e.items[0];
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, composed, &.{
        .{ 21, 5 },
        .{ 22, 5 },
        .{ 23, 5 },
        .{ 24, 5 },
        .{ 25, 5 },
    });

    const safe =
        \\const ext = @import("ext.zig");
        \\fn Triple(comptime T: type) type {
        \\    return struct { a: T, b: T, c: T };
        \\}
        \\fn Pair(comptime A: type, comptime B: type) type {
        \\    return struct { first: A, second: B };
        \\}
        \\fn Fixed(comptime N: usize, comptime T: type) type {
        \\    return struct { items: [N]T };
        \\}
        \\fn Loop(comptime T: type) type {
        \\    return Loop(T);
        \\}
        \\fn take_small(
        \\    a: Triple(u32),
        \\    b: Pair(u64, u32),
        \\    c: Fixed(2, u64),
        \\    d: Triple(ext.Unknown),
        \\    e: Loop(u64),
        \\) void {
        \\    _ = .{ a, b, c, d, e };
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, safe);
}

test "c integer types and error sets contribute their abi sizes" {
    const reported =
        \\const ErrA = error{ Busy, Closed };
        \\const ErrB = error{Timeout};
        \\fn take_c(
        \\    a: struct { a: u128, b: c_int },
        \\    b: struct { a: u128, b: anyerror },
        \\    c: struct { a: u128, b: error{ Busy, Closed } },
        \\    d: struct { a: u128, b: ErrA || ErrB },
        \\    e: extern struct { f0: c_int, f1: u64, f2: ?*u8 },
        \\    f: struct { a: c_longlong, b: c_ulonglong, c: c_char },
        \\    g: struct { a: c_longdouble, b: c_longdouble, c: c_short },
        \\    h: [5]c_long,
        \\    i: [9]c_ushort,
        \\    j: [17]c_char,
        \\) void {
        \\    _ = .{ a, b, c, d, e, f, g, h, i, j };
        \\}
        \\
    ;

    const quiet =
        \\fn take_small_c(
        \\    a: struct { a: c_int, b: c_uint, c: c_long, d: c_ulong },
        \\    b: struct { a: c_longlong, b: c_longdouble },
        \\    c: struct { a: [12]u8, b: anyerror, c: error{ Busy, Closed } },
        \\) void {
        \\    _ = .{ a, b, c };
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, reported, &.{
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
    });

    try testing.expect_quiet(@This(), .zig, quiet);
}

test "sentinel-terminated arrays include the sentinel element in their size" {
    const reported =
        \\fn sentinel(a: [16:0]u8, b: [17:0]u8, c: [2:0]u64) void {
        \\    _ = .{ a, b, c };
        \\}
        \\
    ;

    const quiet =
        \\fn small_sentinel(a: [15:0]u8, b: [1:0]u64, c: [0:0]u8) void {
        \\    _ = .{ a, b, c };
        \\}
        \\
    ;

    var findings = try testing.analyze(@This(), .zig, reported);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 3), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "17 bytes") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "18 bytes") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "24 bytes") != null);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "alignment padding in structs, extern structs, optionals, and error unions is sized" {
    const reported =
        \\fn take_padded(
        \\    a: struct { a: ?u64, b: u32 },
        \\    b: extern struct { a: f32, b: ?*u8, c: u16 },
        \\    c: struct { a: anyerror!u64, b: u33 },
        \\    d: ?struct { a: u64, b: u8 },
        \\    e: anyerror!struct { a: u64, b: u8 },
        \\    f: struct { a: ?[*c]u8, b: u8 },
        \\    g: struct { a: ?*allowzero u8, b: u8 },
        \\) void {
        \\    _ = .{ a, b, c, d, e, f, g };
        \\}
        \\
    ;

    const quiet =
        \\fn take_unaligned(
        \\    a: extern struct { a: u8, b: u64 align(1), c: u8 },
        \\    b: struct { a: u64 align(1), b: u8 },
        \\    c: struct { a: u64, b: u32, c: u32 },
        \\    d: extern struct { a: f32, b: u32, c: ?*u8 },
        \\    e: union(enum(u32)) { a: u8, b: u16 },
        \\) void {
        \\    _ = .{ a, b, c, d, e };
        \\}
        \\
    ;

    var findings = try testing.analyze(@This(), .zig, reported);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 7), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "24 bytes") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "24 bytes") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "24 bytes") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(3), "24 bytes") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(4), "24 bytes") != null);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "an inferred-tag enum stays quiet in packed containers and sizes in normal structs" {
    const inferred_packed =
        \\const Inferred = enum { a, b, c, d };
        \\const PackedStruct = packed struct { mode: Inferred, a: u64, b: u64 };
        \\const PackedUnion = packed union { mode: Inferred, wide: u128 };
        \\fn take(a: PackedStruct, b: PackedUnion) u64 {
        \\    return a.a + @as(u64, @truncate(b.wide));
        \\}
        \\
    ;

    const explicit_and_normal =
        \\const Inferred = enum { a, b, c, d };
        \\const Explicit = enum(u2) { a, b, c, d };
        \\const PackedExplicit = packed struct { mode: Explicit, a: u64, b: u64 };
        \\const NormalInferred = struct { a: u128, mode: Inferred };
        \\fn take(a: PackedExplicit, b: NormalInferred) u64 {
        \\    return a.a + @as(u64, @truncate(b.a));
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, inferred_packed);
    try testing.expect_anchors(@This(), .zig, explicit_and_normal, &.{
        .{ 5, 9 },
        .{ 5, 28 },
    });
}

test "inline anonymous options structs over 16 bytes report while pointers stay quiet" {
    const reported =
        \\fn run(options: struct { a: []const u8, b: []const u8 }) usize {
        \\    return options.a.len + options.b.len;
        \\}
        \\
    ;

    const quiet =
        \\fn by_pointer(options: *const struct { a: []const u8, b: []const u8 }) usize {
        \\    return options.a.len + options.b.len;
        \\}
        \\fn small(options: struct { a: u64, b: u64 }) u64 {
        \\    return options.a + options.b;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, reported, &.{.{ 1, 8 }});
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "TIGER-1810 a context method's receiver reports while the parameters std fixes stay quiet" {
    const source = "const std = @import(\"std\");\n" ++
        "const Key = struct { a: u64, b: u64, c: u64 };\nconst KeyCtx = struct {\n" ++
        "    a: u64,\n    b: u64,\n    c: u64,\n" ++
        "    pub fn hash(ctx: KeyCtx, key: Key) u64 {\n        return key.a + ctx.a;\n    }\n" ++
        "    pub fn eql(ctx: *const KeyCtx, left: Key, right: Key) bool {\n" ++
        "        return left.a + ctx.a == right.a;\n    }\n};\n" ++
        "const Map = std.HashMapUnmanaged(Key, u32, KeyCtx, 80);\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 7, 17 }});
}
