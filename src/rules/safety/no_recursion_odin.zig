const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion = @import("no_recursion.zig");
const scan = scylla.scan;
const Basic = OdinResolver.Basic;
const Choices = @import("no_recursion_choices.zig");
const Context = @import("../context.zig");
const ExtraGraph = no_recursion.ExtraGraph;
const OdinResolver = @import("../odin_resolver.zig");
const OdinView = scylla.odin.View;
const Operand = OdinResolver.Operand;
const Parameter = scylla.View.Parameter;
const Type = OdinResolver.Type;
const Untyped = OdinResolver.Untyped;

const Argument = struct {
    is_embedding: bool,
    name: []const u8,
    operand: Operand,
};

const Arguments = struct {
    count: u32 = 0,
    held: [argument_count_max]Argument = undefined,
    is_open: bool = false,
    is_spread: bool = false,
    named_count: u32 = 0,

    const Slot = struct { is_variadic: bool, name: []const u8, position: u32 };

    fn given_to(arguments: *const Arguments, slot: *const Slot) ?[]const Argument {
        const count = arguments.positional_count();
        const named = arguments.held[count..arguments.count];

        const found = for (named, 0..) |*argument, index| {
            if (std.mem.eql(u8, argument.name, slot.name)) break named[index..][0..1];
        } else named[0..0];

        if (slot.position >= count) return found;
        if (found.len > 0) return null;
        return arguments.held[slot.position..if (slot.is_variadic) count else slot.position + 1];
    }

    fn positional_count(arguments: *const Arguments) u32 {
        assert(arguments.count <= argument_count_max);
        assert(arguments.named_count <= arguments.count);

        return arguments.count - arguments.named_count;
    }
};

const Called = union(enum) { group: OdinView, procedure: OdinView };

const Callees = struct {
    bindings: [callee_slot_count]u32 = @splat(absent),
    held: [callee_slot_count]?Called = @splat(null),

    fn called_by(callees: *Callees, types: *const OdinResolver, call: OdinView) ?Called {
        assert(call.kind() == .call_expression);

        const callee = unwrapped((call.as_call() orelse return null).callee() orelse return null);
        if (callee.kind() != .identifier_node) return null;

        const binding = switch (types.bound_at(callee)) {
            .none, .several => return null,
            .one => |bound| bound,
        };

        assert(binding != absent);

        const slot = binding % callee_slot_count;

        if (callees.bindings[slot] != binding) {
            callees.bindings[slot] = binding;
            callees.held[slot] = called_through(types, callee, binding);
        }

        return callees.held[slot];
    }
};

const Candidate = struct {
    default_count: u32 = 0,
    is_plain: bool,
    procedure: OdinView,
    total: Range = .{ .high = 0, .low = 0 },

    fn add(candidate: *Candidate, cost: *const Range) void {
        assert(cost.low <= cost.high);

        const high = if (cost.high == unbounded) unbounded else square_of(cost.high);

        candidate.total = .{
            .high = @min(candidate.total.high + high, unbounded),
            .low = candidate.total.low + square_of(cost.low),
        };

        assert(candidate.total.low <= candidate.total.high);
    }
};

const Candidates = struct {
    count: u32 = 0,
    held: [candidate_count_max]Candidate = undefined,

    fn add(candidates: *Candidates, candidate: *const Candidate) bool {
        assert(candidates.count <= candidate_count_max);

        if (candidates.count == candidate_count_max) return false;

        candidates.held[candidates.count] = candidate.*;
        candidates.count += 1;

        return true;
    }

    fn slice(candidates: *const Candidates) []const Candidate {
        assert(candidates.count <= candidate_count_max);

        return candidates.held[0..candidates.count];
    }
};

const Range = struct {
    high: u32,
    low: u32,

    fn from(low: u32) Range {
        assert(low < unbounded);

        return .{ .high = unbounded, .low = low };
    }

    fn joined(range: *const Range, other: Range) Range {
        assert(range.low <= range.high);
        assert(other.low <= other.high);

        return .{ .high = @max(range.high, other.high), .low = @min(range.low, other.low) };
    }
};

const absent = std.math.maxInt(u32);
const alias_hop_max: u32 = 4;
const argument_count_max: u32 = 16;
const broadcast_depth_max: u32 = 4;
const callee_slot_count: u32 = 256;
const candidate_count_max: u32 = 32;
const conditional_attributes = [_][]const u8{
    "disabled",
    "enable_target_feature",
    "require_target_feature",
};

const distance_any: u32 = 10;
const distance_broadcast: u32 = 6;
const distance_complex: u32 = 5;
const distance_default: u32 = 1;
const distance_family: u32 = 2;
const distance_matrix: u32 = 7;
const distance_multi_pointer: u32 = 4;
const distance_other_family: u32 = 2;
const distance_procedure: u32 = 3;
const distance_raw_pointer: u32 = 5;
const distance_subtype: u32 = 5;
const distance_variant: u32 = 1;
const distance_variant_converted: u32 = 3;
const endianness_length: u32 = 2;
const endianness_names = [_][]const u8{ "be", "le" };
const integer_name = "int";
const member_count_max: u32 = 128;
const nil_names = [_][]const u8{ "any", "cstring", "cstring16", "rawptr", "typeid" };
const peel_depth_max: u32 = 8;
const square_max: u32 = 301;
const unbounded: u32 = 1 << 20;
const width_default: u7 = 64;
const width_longest = "128";
const widths = [_]struct { bits: u7, name: []const u8 }{
    .{ .bits = 16, .name = "16" },
    .{ .bits = 32, .name = "32" },
    .{ .bits = 64, .name = "64" },
    .{ .bits = 8, .name = "8" },
};

pub fn edges_collect(context: *const Context, extra: *ExtraGraph) void {
    assert(context.front.language == .odin);
    assert(context.tables.functions().len > 0);

    const types: OdinResolver = .init(context);
    var callees: Callees = .{};
    var choices: Choices = .{};

    for (context.front.nodes_of(.call)) |node| {
        const view = context.view(node);
        if (view.odin.kind() != .call_expression) continue;

        const called = callees.called_by(&types, view.odin) orelse continue;
        const caller = no_recursion.owner_function_row(context, view) orelse continue;

        const procedure = switch (called) {
            .group => |group| group: {
                var candidates: Candidates = .{};

                if (!candidates_collect(
                    &types,
                    &.{ .call = view.odin, .group = group },
                    &candidates,
                )) continue;

                if (candidates.count == 0) continue;

                if (cheapest_of(candidates.slice())) |cheapest| break :group cheapest;

                choice_push(context, &choices, caller, candidates.slice());

                continue;
            },
            .procedure => |procedure| procedure,
        };

        const target = no_recursion.function_row_of_node(
            context,
            procedure.index(),
        ) orelse continue;

        extra.push(context, .{ .call = view.span(), .source = caller, .target = target });
    }

    choices.mark(context, extra);
}

fn arguments_of(types: *const OdinResolver, call: OdinView) ?Arguments {
    assert(call.kind() == .call_expression);

    var arguments: Arguments = .{};
    var name: []const u8 = "";
    var tag: ?OdinView = null;
    var views = (call.as_call() orelse return null).arguments();

    for (0..views.remaining) |_| {
        const view = views.next() orelse return arguments;

        if (names_an_argument(view)) {
            name = view.text(types.context.source);

            continue;
        }

        const is_a_prefix = view.kind() == .tag and OdinResolver.tagged_by(view) != null;

        if (is_a_prefix) {
            tag = view;

            continue;
        }

        if (arguments.count == argument_count_max) return null;

        const whole = tag orelse view;
        const operand: Operand = if (arguments.is_open) .unknown else types.operand_of(whole);

        tag = null;

        const is_embedding = switch (operand) {
            .typed => |*held| types.may_embed(held),
            .unknown, .untyped => false,
        };

        arguments.held[arguments.count] = .{
            .is_embedding = is_embedding,
            .name = name,
            .operand = operand,
        };

        arguments.count += 1;

        if (name.len > 0) {
            arguments.named_count += 1;
            name = "";
        } else if (operand == .unknown) {
            if (view.kind() == .variadic_expression) arguments.is_spread = true;
            if (may_yield_several(view)) arguments.is_open = true;
        } else {
            assert(!arguments.is_open);
        }
    }

    return arguments;
}

fn called_through(types: *const OdinResolver, callee: OdinView, binding: u32) ?Called {
    assert(callee.kind() == .identifier_node);
    assert(binding != absent);

    const holder = types.holder_of(binding) orelse return null;
    if (holder.kind() == .procedure_declaration) return null;

    const followed = followed_from(types, callee) orelse return null;

    return switch (followed.kind()) {
        .overloaded_procedure_declaration, .procedure_group => .{ .group = followed },
        .procedure, .procedure_declaration => .{ .procedure = followed },
        else => null,
    };
}

fn candidate_of(
    types: *const OdinResolver,
    procedure: OdinView,
    arguments: *const Arguments,
) ?Candidate {
    const context = types.context;

    assert(procedure.index() < context.front.node_count());

    const function = context.view(procedure.index()).as_function() orelse return null;
    const is_plain = !arguments.is_open and !holds_a_condition(procedure);
    const positional_count = arguments.positional_count();
    var candidate: Candidate = .{ .is_plain = is_plain, .procedure = procedure };
    var is_variadic = false;
    var named_count: u32 = 0;
    var parameters = function.parameters();
    var position: u32 = 0;

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;

        const given = arguments.given_to(&.{
            .is_variadic = parameter.variadic,
            .name = name_of(context, &parameter),
            .position = position,
        }) orelse return null;

        if (position >= positional_count) named_count += @intCast(given.len);

        if (given.len == 0) {
            if (parameter.default == null) {
                const may_be_left_out = arguments.is_open or parameter.variadic;
                if (!may_be_left_out) return null;
            } else {
                candidate.default_count += 1;
            }
        }

        if (!is_accepted(types, &candidate, &parameter, given)) return null;

        position += 1;

        if (parameter.variadic) {
            is_variadic = true;
            position = @max(position, positional_count);
        }
    }

    if (named_count != arguments.named_count) return null;
    if (positional_count > position) return null;

    if (is_variadic) {
        candidate.is_plain = false;
    } else {
        if (arguments.is_spread) return null;
    }

    return candidate;
}

fn candidates_collect(
    types: *const OdinResolver,
    options: *const struct { call: OdinView, group: OdinView },
    candidates: *Candidates,
) bool {
    assert(options.call.kind() == .call_expression);
    assert(candidates.count == 0);

    const brace = options.group.token_first(.brace_open) orelse return false;
    const arguments = arguments_of(types, options.call) orelse return false;
    var members = options.group.children();

    for (0..member_count_max) |_| {
        const member = members.next() orelse return true;
        if (member.token_start() < brace) continue;

        const procedure = member_visible(types, member) orelse return false;
        const candidate = candidate_of(types, procedure, &arguments) orelse continue;
        if (!candidates.add(&candidate)) return false;
    }

    return members.next() == null;
}

fn cheapest_of(candidates: []const Candidate) ?OdinView {
    assert(candidates.len > 0);
    assert(candidates.len <= candidate_count_max);

    var best = &candidates[0];

    for (candidates[1..]) |*candidate| {
        if (candidate.total.high < best.total.high) best = candidate;
    }

    if (candidates.len == 1) return best.procedure;
    if (!best.is_plain) return null;

    for (candidates) |*candidate| {
        if (candidate == best) continue;
        if (!candidate.is_plain) return null;
        if (candidate.default_count != best.default_count) return null;
        if (candidate.total.high == best.total.high) return null;
        if (candidate.total.low < best.total.high) return null;
    }

    return best.procedure;
}

fn choice_push(
    context: *const Context,
    choices: *Choices,
    caller: u32,
    candidates: []const Candidate,
) void {
    assert(caller < context.tables.functions().len);
    assert(candidates.len > 1);

    var targets: [candidate_count_max]u32 = undefined;

    for (candidates, 0..) |*candidate, index| {
        targets[index] = no_recursion.function_row_of_node(
            context,
            candidate.procedure.index(),
        ) orelse return;
    }

    choices.push(caller, targets[0..candidates.len]);
}

fn cost_converted(
    types: *const OdinResolver,
    options: struct { source: *const Type, target: *const Type },
) ?Range {
    const origin = types.base_of(options.source);
    const base = types.base_of(options.target);

    if (is_hidden(&origin)) return .from(distance_default);

    const is_a_pointer = switch (origin.head()) {
        .multi_pointer, .pointer => true,
        else => false,
    };

    return switch (base.head()) {
        .basic => |basic| switch (basic.family) {
            .any => .from(distance_any),
            .complex => switch (origin.head()) {
                .basic => |held| if (held.family == .float) .from(distance_complex) else null,
                else => null,
            },
            .raw_pointer => if (is_a_pointer) .from(distance_raw_pointer) else null,
            else => null,
        },
        .form => |form| switch (types.context.view(form).odin.kind()) {
            .matrix_type => .from(distance_matrix),
            else => null,
        },
        .multi_pointer, .pointer => {
            if (!is_a_pointer) return null;

            const pointee = base.element();
            const relation = types.relation(.{ .left = &origin.element(), .right = &pointee });
            return if (relation == .different) null else .from(distance_multi_pointer);
        },
        .layout, .spelled, .unknown => .from(0),
        .procedure => if (origin.head() == .procedure) .from(distance_procedure) else null,
        else => null,
    };
}

fn cost_direct(types: *const OdinResolver, argument: *const Argument, target: *const Type) ?Range {
    assert(target.count > 0);

    const plain = switch (argument.operand) {
        .typed => |*held| switch (types.relation(.{ .left = held, .right = target })) {
            .different => cost_converted(types, .{ .source = held, .target = target }),
            .same => return .{ .high = 0, .low = 0 },
            .unsure => return .from(0),
        },
        .unknown => return .from(0),
        .untyped => |*held| cost_untyped(types, held, target),
    };

    const is_subtype = argument.is_embedding and types.may_be_embedded(target);
    const subtype: ?Range = if (is_subtype) .from(distance_subtype) else null;

    return least(&.{
        .left = least(&.{ .left = plain, .right = subtype }),
        .right = cost_in_union(types, argument, target),
    });
}

fn cost_in_basic(untyped: *const Untyped, basic: *const Basic) ?Range {
    assert(basic.name.len > 0);

    if (untyped.family == .nil) return cost_of_nil(scan.word_in(&nil_names, basic.name));
    if (basic.family == .any) return .from(distance_any);

    const is_number = switch (basic.family) {
        .complex, .float, .integer, .rune => true,
        .any, .boolean, .raw_pointer, .string, .typeid => false,
    };

    return switch (untyped.family) {
        .boolean => switch (basic.family) {
            .boolean => cost_in_family(untyped, basic),
            .integer, .rune => .from(distance_other_family),
            else => null,
        },
        .float => if (basic.family == .float)
            cost_in_family(untyped, basic)
        else if (is_number)
            .from(distance_other_family)
        else
            null,
        .integer => switch (basic.family) {
            .complex, .float => .from(distance_other_family),
            .integer => cost_of_integer(untyped, basic),
            .rune => .from(distance_default),
            else => null,
        },
        .length => if (!is_number)
            null
        else if (std.mem.eql(u8, basic.name, integer_name))
            .{ .high = distance_default, .low = 0 }
        else
            .from(distance_default),
        .nil => unreachable,
        .rune => if (basic.family == .rune)
            cost_in_family(untyped, basic)
        else if (is_number)
            .from(distance_default)
        else
            null,
        .string => if (basic.family == .string) cost_in_family(untyped, basic) else null,
    };
}

fn cost_in_family(untyped: *const Untyped, basic: *const Basic) Range {
    assert(untyped.family != .nil);
    assert(basic.name.len > 0);

    const defaulted = OdinResolver.type_defaulted(&.{ .untyped = untyped.* });
    const is_default = std.mem.eql(u8, defaulted.head().basic.name, basic.name);
    const is_nearest = is_default and untyped.is_constant;

    return .{
        .high = if (is_nearest) distance_default else distance_family,
        .low = distance_default,
    };
}

fn cost_in_union(
    types: *const OdinResolver,
    argument: *const Argument,
    target: *const Type,
) ?Range {
    const holder = union_of(types, target) orelse return null;
    var cost: ?Range = null;
    var variants = holder.children_of(.type);
    const is_sole = holder.children_of(.type).count() == 1;

    for (0..variants.remaining) |_| {
        const child = variants.next() orelse break;
        const variant = types.type_spelled(child);

        const held: ?Range = switch (argument.operand) {
            .typed => |*typed| switch (types.relation(.{ .left = typed, .right = &variant })) {
                .different => blk: {
                    const is_converted = is_sole or may_be_converted(types, argument, &variant);
                    break :blk if (is_converted) .from(distance_variant_converted) else null;
                },
                .same => return .{ .high = distance_variant, .low = distance_variant },
                .unsure => .from(distance_variant),
            },
            .unknown => unreachable,
            .untyped => |*untyped| if (may_take_a_constant(types, untyped, &variant))
                .from(distance_variant_converted)
            else
                null,
        };

        cost = least(&.{ .left = cost, .right = held });
    }

    return cost;
}

fn cost_of(types: *const OdinResolver, argument: *const Argument, target: *const Type) ?Range {
    var current = target.*;
    var is_sure = true;
    var penalty: u32 = 0;

    assert(target.count > 0);

    for (0..broadcast_depth_max) |_| {
        if (cost_direct(types, argument, &current)) |cost| {
            const is_bounded = is_sure and cost.high < unbounded;

            return .{
                .high = if (is_bounded) cost.high + penalty else unbounded,
                .low = cost.low + penalty,
            };
        }

        switch (argument.operand) {
            .typed, .unknown => {},
            .untyped => |held| if (held.family == .nil) return null,
        }

        const base = types.base_of(&current);

        switch (base.head()) {
            .array => |length| {
                if (length == null) is_sure = false;
            },
            else => return null,
        }

        current = base.element();
        penalty += distance_broadcast;
    }

    return .from(0);
}

fn cost_of_integer(untyped: *const Untyped, basic: *const Basic) ?Range {
    assert(untyped.family == .integer);
    assert(basic.family == .integer);

    if (!untyped.is_constant) return cost_in_family(untyped, basic);

    const value = untyped.value orelse return .from(distance_default);

    return if (fits(basic.name, value)) cost_in_family(untyped, basic) else null;
}

fn cost_of_nil(has_nil: bool) ?Range {
    const cost: ?Range = if (has_nil)
        .{ .high = distance_default, .low = distance_default }
    else
        null;

    if (cost) |held| assert(held.low == held.high);

    return cost;
}

fn cost_untyped(types: *const OdinResolver, untyped: *const Untyped, target: *const Type) ?Range {
    const base = types.base_of(target);
    const is_nil = untyped.family == .nil;

    assert(base.count > 0);

    const holder = switch (base.head()) {
        .array => return null,
        .basic => |*basic| return cost_in_basic(untyped, basic),
        .declared, .form => types.declaration_of(&base) orelse return .from(0),
        .dynamic_array, .map, .multi_pointer, .pointer, .procedure, .slice => {
            return cost_of_nil(is_nil);
        },
        .layout, .spelled, .unknown => return .from(0),
        .specialized => unreachable,
    };

    return switch (holder.kind()) {
        .bit_set_type, .enum_declaration, .enum_type => cost_of_nil(is_nil),
        .matrix_type => if (is_nil) null else .from(distance_matrix),
        .union_declaration, .union_type => if (is_nil) .from(distance_default) else null,
        else => null,
    };
}

fn declared_by(types: *const OdinResolver, name: OdinView) ?OdinView {
    assert(name.kind() == .identifier_node);

    const binding = switch (types.bound_at(name)) {
        .none, .several => return null,
        .one => |bound| bound,
    };

    const holder = types.holder_of(binding) orelse return null;

    switch (holder.kind()) {
        .assignment_statement, .var_declaration, .variable_declaration => {
            if (no_recursion.is_reassigned(types.context, binding)) return null;
        },
        .const_declaration => {},
        .overloaded_procedure_declaration, .procedure_declaration => return holder,
        else => return null,
    }

    const value = types.value_of(holder, binding) orelse return null;
    return if (value.ordinal == null) value.view else null;
}

fn fits(name: []const u8, value: i128) bool {
    assert(name.len > 0);

    const is_unsigned = name[0] == 'u';
    var digits = name[1..];

    for (endianness_names) |ending| {
        if (std.mem.endsWith(u8, digits, ending)) digits.len -= endianness_length;
    }

    if (std.mem.eql(u8, digits, width_longest)) return value >= 0 or !is_unsigned;

    const bits = for (widths) |width| {
        if (std.mem.eql(u8, digits, width.name)) break width.bits;
    } else width_default;

    const limit = @as(i128, 1) << (if (is_unsigned) bits else bits - 1);
    const least_value = if (is_unsigned) 0 else -limit;

    assert(least_value < limit);

    return value >= least_value and value < limit;
}

fn followed_from(types: *const OdinResolver, start: OdinView) ?OdinView {
    assert(start.index() < start.tree.count());

    var current = unwrapped(start);

    for (0..alias_hop_max + 1) |_| {
        if (current.kind() != .identifier_node) return current;

        current = unwrapped(declared_by(types, current) orelse return null);
    }

    return null;
}

fn holds_a_condition(procedure: OdinView) bool {
    assert(procedure.index() < procedure.tree.count());

    const literal = procedure.child_first_of(.procedure) orelse procedure;

    return literal.child_first_of(.where_clause) != null;
}

fn is_accepted(
    types: *const OdinResolver,
    candidate: *Candidate,
    parameter: *const Parameter,
    given: []const Argument,
) bool {
    const node = parameter.node.odin;
    const target = type_of(types, parameter);

    assert(given.len <= argument_count_max);

    if (target.is_open()) candidate.is_plain = false;
    if (is_polymorphic(node)) candidate.is_plain = false;

    const is_tagged = node.child_first_of(.tag) != null;

    for (given) |*argument| {
        const cost = cost_of(types, argument, &target);

        if (is_tagged) {
            const is_possible = cost != null or may_be_an_integer(types, &argument.operand);
            if (!is_possible) return false;

            candidate.add(&.from(if (cost) |held| held.low else distance_any));
        } else {
            candidate.add(&(cost orelse return false));
        }
    }

    return true;
}

fn is_hidden(held: *const Type) bool {
    assert(held.count > 0);

    return switch (held.head()) {
        .layout, .spelled, .unknown => true,
        else => false,
    };
}

fn is_polymorphic(node: OdinView) bool {
    assert(node.token_start() < node.token_end());
    assert(node.token_end() <= node.raw.len);

    const kinds = node.raw[node.token_start()..node.token_end()];

    return std.mem.findScalar(scylla.odin.Kind, kinds, .dollar) != null;
}

fn least(pair: *const struct { left: ?Range, right: ?Range }) ?Range {
    const first = pair.left orelse return pair.right;
    const second = pair.right orelse return pair.left;

    return first.joined(second);
}

fn may_be_an_integer(types: *const OdinResolver, operand: *const Operand) bool {
    const held = switch (operand.*) {
        .typed => |*typed| types.base_of(typed),
        .unknown => return true,
        .untyped => |untyped| return switch (untyped.family) {
            .integer, .length, .rune => true,
            .boolean, .float, .nil, .string => false,
        },
    };

    return switch (held.head()) {
        .basic => |basic| basic.family == .integer or basic.family == .rune,
        .declared, .form => {
            const holder = types.declaration_of(&held) orelse return true;

            return switch (holder.kind()) {
                .enum_declaration, .enum_type => true,
                else => false,
            };
        },
        .spelled, .unknown => true,
        else => false,
    };
}

fn may_be_converted(
    types: *const OdinResolver,
    argument: *const Argument,
    target: *const Type,
) bool {
    assert(argument.operand == .typed);
    assert(target.count > 0);

    if (argument.is_embedding) {
        if (types.may_be_embedded(target)) return true;
    }

    return cost_converted(types, .{ .source = &argument.operand.typed, .target = target }) != null;
}

fn may_take_a_constant(
    types: *const OdinResolver,
    untyped: *const Untyped,
    target: *const Type,
) bool {
    const base = types.base_of(target);

    assert(base.count > 0);

    return switch (base.head()) {
        .array => untyped.family != .nil,
        else => cost_untyped(types, untyped, target) != null or union_of(types, &base) != null,
    };
}

fn may_yield_several(view: OdinView) bool {
    assert(view.index() < view.tree.count());

    var current = view;

    for (0..peel_depth_max) |_| {
        switch (current.kind()) {
            .call_expression, .selector_call_expression, .variadic_expression => return true,
            .or_return_expression, .parenthesized_expression => {
                current = current.child_first() orelse return false;
            },
            .member_expression => current = current.children().last() orelse return false,
            else => return false,
        }
    }

    return true;
}

fn member_visible(types: *const OdinResolver, member: OdinView) ?OdinView {
    assert(member.index() < member.tree.count());

    const procedure = followed_from(types, member) orelse return null;

    switch (procedure.kind()) {
        .procedure => return procedure,
        .procedure_declaration => {},
        else => return null,
    }

    const attributes = procedure.child_first_of(.attributes) orelse return procedure;
    var held = attributes.children_of(.attribute);

    for (0..held.remaining) |_| {
        const attribute = held.next() orelse return procedure;
        var names = attribute.children_of(.identifier_node);

        for (0..names.remaining) |_| {
            const name = names.next() orelse break;
            const text = name.text(types.context.source);
            if (scan.word_in(&conditional_attributes, text)) return null;
        }
    }

    return procedure;
}

fn name_of(context: *const Context, parameter: *const Parameter) []const u8 {
    assert(parameter.span.end() <= context.source.len);

    const token = parameter.name orelse return "";

    return context.text(parameter.node.odin.token_at(token));
}

fn names_an_argument(view: OdinView) bool {
    assert(view.token_end() <= view.raw.len);

    if (view.kind() != .identifier_node) return false;

    for (view.raw[view.token_end()..]) |kind| {
        if (!kind.is_trivia()) return kind == .equal;
    }

    return false;
}

fn square_of(distance: u32) u32 {
    assert(distance < unbounded);

    return @min(distance *| distance, square_max);
}

fn type_of(types: *const OdinResolver, parameter: *const Parameter) Type {
    assert(parameter.node.odin.index() < types.context.front.node_count());

    if (parameter.type_of) |typed| {
        const variadic = typed.odin.child_first_of(.variadic_type) orelse {
            return types.type_spelled(typed.odin);
        };

        return types.type_spelled(variadic.child_first() orelse variadic);
    }

    const value = parameter.default orelse return .of(&.unknown);
    return OdinResolver.type_defaulted(&types.operand_of(value.odin));
}

fn union_of(types: *const OdinResolver, target: *const Type) ?OdinView {
    const base = types.base_of(target);
    const holder = types.declaration_of(&base) orelse return null;

    return switch (holder.kind()) {
        .union_declaration, .union_type => holder,
        else => null,
    };
}

fn unwrapped(root: OdinView) OdinView {
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..peel_depth_max) |_| {
        if (current.kind() != .parenthesized_expression) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= root.index());

    return current;
}
