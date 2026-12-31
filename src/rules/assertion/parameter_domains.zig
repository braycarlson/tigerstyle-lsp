const std = @import("std");
const scylla = @import("scylla");
const Context = @import("../context.zig");
const Limits = @import("../../limits.zig");
const domain_lookups = @import("domain_lookups.zig");
const javascript = @import("assert_parameters_javascript.zig");
const remote_domains = @import("remote_domains.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const assert = std.debug.assert;
const FieldPath = remote_domains.FieldPath;
const Function = scylla.View.Function;
const Holders = @import("remote_types.zig").Holders;
const Parameter = scylla.View.Parameter;
const View = scylla.View;
const ZigKind = scylla.zig.Kind;
const ZigView = scylla.zig.View;

depended: bool,
functions: Marks,
impossible: Marks,
remote: ?*remote_domains.Cache,

const Marks = std.bit_set.Static(Limits.function_count_max_default);
const Domains = @This();

const Names = struct {
    values: [64][]const u8,
    count: u32,

    fn contains(names: *const Names, text: []const u8) bool {
        assert(names.count <= names.values.len);
        assert(text.len > 0);

        for (names.values[0..names.count]) |name| {
            if (std.mem.eql(u8, name, text)) return true;
        }

        return false;
    }

    fn mentions(names: *const Names, context: *const Context, span: scylla.Span) bool {
        assert(names.count <= names.values.len);
        assert(span.end() <= context.source.len);

        for (names.values[0..names.count]) |name| {
            if (span_mentions_path(context, span, name)) return true;
        }

        return false;
    }
};

const Guard = enum { fails, returns };

const Kind = enum {
    arithmetic_total,
    opaque_value,
    pointer,
    value,
};

const CounterBound = struct {
    after: u32,
    guard: bool,
    proven: u64,
};

const CounterQuery = struct {
    counter: []const u8,
    index: u32,
    minimum: u64,
    open: u32,
};

const Interval = struct {
    high: i256,
    low: i256,

    fn empty(interval: *const Interval) bool {
        return interval.low > interval.high;
    }

    fn fits(options: struct { interval: *const Interval, limit: *const Interval }) bool {
        assert(options.interval.low <= options.interval.high);
        assert(options.limit.low <= options.limit.high);

        return options.interval.low >= options.limit.low and
            options.interval.high <= options.limit.high;
    }

    fn intersect(options: struct { left: *const Interval, right: *const Interval }) Interval {
        assert(options.left.low <= options.left.high);
        assert(options.right.low > std.math.minInt(i256));
        assert(options.right.high < std.math.maxInt(i256));

        const result: Interval = .{
            .high = @min(options.left.high, options.right.high),
            .low = @max(options.left.low, options.right.low),
        };

        assert(result.low >= options.left.low);
        assert(result.high <= options.left.high);

        return result;
    }
};

const Constraint = union(enum) {
    exclude: Interval,
    include: Interval,

    fn valid(constraint: *const Constraint) bool {
        return switch (constraint.*) {
            .exclude => |*range| range.low <= range.high and
                range.low > std.math.minInt(i256) and
                range.high < std.math.maxInt(i256),
            .include => |*range| range.low > std.math.minInt(i256) and
                range.high < std.math.maxInt(i256),
        };
    }
};

const Constraints = struct {
    count: u32,
    items: [constraint_count_max]Constraint,

    const empty: Constraints = .{ .count = 0, .items = undefined };

    fn add(constraints: *Constraints, item: *const Constraint) void {
        assert(constraints.count <= constraint_count_max);
        assert(item.valid());

        if (constraints.count == constraint_count_max) return;

        constraints.items[constraints.count] = item.*;
        constraints.count += 1;

        assert(constraints.count <= constraint_count_max);
    }

    fn apply(constraints: *const Constraints, initial: *const Interval) Interval {
        assert(initial.low <= initial.high);
        assert(constraints.count <= constraint_count_max);

        var current = initial.*;

        for (0..constraints.count + 1) |_| {
            const before = current;

            for (constraints.items[0..constraints.count]) |*item| {
                current = apply_constraint(&current, item);
                if (current.empty()) return current;
            }

            if (current.low == before.low) {
                if (current.high == before.high) break;
            }
        }

        return current;
    }
};

pub const ArithmeticOutcome = union(enum) {
    aliased: []const u8,
    recorded: u32,
    refused,
    total,
};

const CondFrame = struct {
    node: ZigView,
    positive: bool,
};

pub const Comparisons = struct {
    count: u32,
    remaining: u32,
    stack: [16]CondFrame,

    pub const step_max: u32 = 32;

    pub fn of(root: ZigView, positive: bool) Comparisons {
        assert(root.kind().is_node());

        var comparisons: Comparisons = .{
            .count = 1,
            .remaining = step_max,
            .stack = undefined,
        };

        comparisons.stack[0] = .{ .node = root, .positive = positive };

        return comparisons;
    }

    pub fn next(comparisons: *Comparisons) ?CondFrame {
        assert(comparisons.count <= comparisons.stack.len);
        assert(comparisons.remaining <= step_max);

        for (0..comparisons.remaining) |_| {
            if (comparisons.count == 0) break;

            comparisons.count -= 1;
            comparisons.remaining -= 1;

            const frame = comparisons.stack[comparisons.count];
            const current = unwrap_grouped(frame.node);

            switch (current.kind()) {
                .bool_not => {
                    const inner = current.child_first() orelse continue;

                    comparisons.stack[comparisons.count] = .{
                        .node = inner,
                        .positive = !frame.positive,
                    };
                    comparisons.count += 1;
                },
                .bool_and => {
                    if (!frame.positive) continue;

                    push_binary_children(current, true, &comparisons.stack, &comparisons.count);
                },
                .bool_or => {
                    if (frame.positive) continue;

                    push_binary_children(current, false, &comparisons.stack, &comparisons.count);
                },
                .bang_equal_node,
                .equal_equal_node,
                .greater_or_equal,
                .greater_than,
                .less_or_equal,
                .less_than,
                => return .{ .node = current, .positive = frame.positive },
                else => {},
            }
        }

        return null;
    }
};

const EvalFrame = struct {
    expanded: bool,
    node: ZigView,
};

const CountedLoop = struct {
    close: u32,
    position: u32,
};

const LoopHeader = struct {
    counter: []const u8,
    path: FieldPath,
    start: u32,
};

pub const SliceUse = union(enum) {
    element: u32,
    handled,
};

const LengthProof = struct {
    length: u64,
    negated: bool,
};

const SliceAccess = struct {
    bound: u64,
    element_end: ?u32,
};

const ParenSpan = struct {
    close: u32,
    open: u32,
};

pub const BoundProof = enum {
    none,
    non_strict,
    strict,

    fn stronger(options: struct { first: BoundProof, second: BoundProof }) BoundProof {
        if (options.first == .strict) return .strict;
        if (options.second == .strict) return .strict;
        if (options.first == .non_strict) return .non_strict;
        if (options.second == .non_strict) return .non_strict;
        return .none;
    }

    fn satisfies(proof: BoundProof, strict: bool) bool {
        if (strict) return proof == .strict;
        return proof != .none;
    }
};

const BoundPair = struct {
    when_false: BoundProof,
    when_true: BoundProof,
};

pub const IndexBoundQuery = struct {
    expression_offset: u32,
    index_name: []const u8,
    slice_tokens: []const scylla.Token,
    strict: bool,
};

const VariableAccess = struct {
    close: u32,
    index_name: []const u8,
    strict: bool,
};

const AndOperands = struct {
    blocked: bool,
    cursor: u32,
    depth: u32,
    remaining: u32,
    start: u32,

    fn before(
        context: *const Context,
        options: struct { offset: u32, start: u32 },
    ) AndOperands {
        assert(options.start <= options.offset);
        assert(options.offset < context.source.len);

        return .{
            .blocked = false,
            .cursor = context.lexer_index_from(options.offset),
            .depth = 0,
            .remaining = and_scan_max,
            .start = context.lexer_index_from(options.start),
        };
    }

    fn next(operands: *AndOperands, context: *const Context) ?[]const scylla.Token {
        assert(operands.remaining <= and_scan_max);
        assert(operands.start <= context.tokens.len);

        for (0..operands.remaining) |_| {
            if (operands.cursor <= operands.start) return null;

            operands.cursor -= 1;
            operands.remaining -= 1;

            const token = context.tokens[operands.cursor];
            if (!scylla.Token.is_significant(token.kind)) continue;

            const text = context.text(token);

            if (scan.word_in(&.{ ")", "]", "}" }, text)) {
                operands.depth += 1;

                continue;
            }

            if (scan.word_in(&.{ "(", "[", "{" }, text)) {
                if (operands.depth > 0) {
                    operands.depth -= 1;

                    continue;
                }

                if (!and_steps_out_of_paren(context, operands.cursor, text)) return null;

                operands.blocked = false;

                continue;
            }

            if (operands.depth > 0) continue;

            if (std.mem.eql(u8, text, "and")) {
                if (operands.blocked) continue;
                return operands.operand(context);
            }

            if (scan.word_in(&.{ ",", "or" }, text)) {
                operands.blocked = true;

                continue;
            }

            if (scan.word_in(&.{ ";", "=", "=>", "return", "orelse", "catch", "|" }, text)) {
                return null;
            }
        }

        return null;
    }

    fn operand(operands: *const AndOperands, context: *const Context) []const scylla.Token {
        assert(operands.start <= operands.cursor);
        assert(operands.cursor < context.tokens.len);

        const start = and_lhs_start(context, .{
            .and_index = operands.cursor,
            .body_start = operands.start,
        });

        return context.tokens[start..operands.cursor];
    }
};

pub const Comparison = struct {
    left: []const scylla.Token,
    negated: bool,
    operator: []const u8,
    right: []const scylla.Token,

    pub fn proves(comparison: *const Comparison, options: struct { flipped: bool }) BoundPair {
        assert(comparison.operator.len > 0);

        const pair = bound_pair(comparison.operator, .{ .flipped = options.flipped });
        if (!comparison.negated) return pair;
        return .{ .when_false = pair.when_true, .when_true = pair.when_false };
    }
};

pub const LengthNames = struct {
    condition: []const u8,
    position: u32,

    pub const position_count: u32 = 1 + 2 * operators_on_length.len;

    pub fn next(names: *LengthNames) ?[]const u8 {
        assert(names.position <= position_count);

        for (names.position..position_count) |position| {
            names.position = @intCast(position + 1);

            const name = names.at(names.position - 1) orelse continue;
            if (name.len > 0) return name;
        }

        return null;
    }

    fn at(names: *const LengthNames, position: u32) ?[]const u8 {
        assert(position < position_count);

        if (position == 0) return prefixed_name(names.condition);

        const operator = operators_on_length[@divTrunc(position - 1, 2)];
        const split = std.mem.find(u8, names.condition, operator) orelse return null;

        const side = if (position % 2 == 1)
            names.condition[0..split]
        else
            names.condition[split + operator.len ..];

        return std.mem.cutSuffix(u8, without_edge_comments(side), ".len");
    }
};

pub const NullNames = struct {
    rest: ?[]const u8,

    pub fn of(condition: []const u8) NullNames {
        assert(condition.len <= std.math.maxInt(u32));

        const trimmed = peel_text_parens(condition);
        if (trimmed.len == 0) return .{ .rest = null };
        if (has_top_level_keyword(&.{ .text = trimmed, .word = "and" })) return .{ .rest = null };
        return .{ .rest = trimmed };
    }

    pub fn next(names: *NullNames) ?[]const u8 {
        const whole = names.rest orelse return null;

        assert(whole.len <= std.math.maxInt(u32));

        var text = whole;

        for (0..whole.len + 1) |_| {
            const split = find_top_level_keyword(0, &.{ .text = text, .word = "or" });
            const part = peel_text_parens(text[0 .. split orelse text.len]);

            names.rest = if (split) |at| text[at + "or".len ..] else null;

            if (name_compared_with_null(&.{ .operator = "==", .text = part })) |name| return name;

            text = names.rest orelse return null;
        }

        return null;
    }
};

pub const Parts = struct {
    context: *const Context,
    rest: ?[]const scylla.Token,
    word: []const u8,

    pub fn of(
        context: *const Context,
        raw_tokens: []const scylla.Token,
        options: *const struct { refused: []const u8, word: []const u8 },
    ) Parts {
        assert(options.word.len > 0);
        assert(raw_tokens.len <= context.tokens.len);

        const tokens = peel_outer_parens(context, raw_tokens);
        const refused = tokens.len == 0 or
            top_level_word(context, tokens, options.refused) != null;

        return .{
            .context = context,
            .rest = if (refused) null else tokens,
            .word = options.word,
        };
    }

    pub fn next(parts: *Parts) ?[]const scylla.Token {
        const tokens = parts.rest orelse return null;

        assert(tokens.len <= parts.context.tokens.len);

        const split = top_level_word(parts.context, tokens, parts.word);

        parts.rest = if (split) |at| tokens[at + 1 ..] else null;

        return tokens[0 .. split orelse tokens.len];
    }
};

pub const empty: Domains = .{
    .depended = false,
    .functions = .empty,
    .impossible = .empty,
    .remote = null,
};

const and_scan_max: u32 = 128;
const arithmetic_depth_max: u32 = 32;
const comment_lead = "//";
const comparison_words = [_][]const u8{ "!=", "<", "<=", "==", ">", ">=" };
const constraint_count_max: u32 = 32;
const eval_step_max: u32 = 64;
const field_depth_max: u32 = 8;
const operators_on_length = [_][]const u8{ "==", "!=", "<=", ">=", "<", ">" };
const parameter_count_max = scylla.limits.parameter_count_max;
const raise_guard_depth_max = 4;
const wrapper_depth_max: u32 = 4;
const expression_scan_max: u32 = 256;

pub fn accepts(
    domains: *Domains,
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const position = parameter.name orelse return false;
    const name = context.front_text(position);
    if (std.mem.eql(u8, name, "_")) return true;

    const body = function.body() orelse return false;
    if (remote_domains.parameter_discarded_only_local(context, body, name)) return true;
    if (domains.has_late_contract(context, function, name)) return false;

    const typed = if (parameter.type_span) |span|
        scan.trim_ascii(context.span_text(span))
    else
        "";

    return remote_domains.parameter_accepts(context, domains.remote.?, function, &.{
        .body = body,
        .name = name,
        .parameter = parameter,
        .typed = typed,
    });
}

pub fn bounded_arithmetic_outcome(
    context: *const Context,
    body: View,
    offset: u32,
    resolved: []const u8,
) ArithmeticOutcome {
    assert(body.span().end() <= context.source.len);
    assert(offset < context.source.len);
    assert(resolved.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return .refused;

    const leaf = context.front.view_at(.name, offset) orelse return .refused;

    assert(body == .zig);
    assert(leaf == .zig);

    const target = leaf.zig;
    if (target.kind() != .identifier_node) return .refused;
    if (target.span().offset != offset) return .refused;
    if (target.index() <= body.zig.index()) return .refused;

    const name = target.text(context.source);
    if (name.len == 0) return .refused;
    if (name_mutated_in(context, body.zig, name)) return .refused;

    const root_expression = arithmetic_root(&.{ .body = body.zig, .target = target }) orelse
        return .refused;
    const parent_outcome = arithmetic_parent_outcome(context, body, root_expression, name);
    if (parent_outcome == .refused) return .refused;

    const limit = integer_interval(resolved) orelse return .refused;
    const narrowed = narrowed_interval(
        context,
        &.{ .body = body.zig, .target = target },
        name,
        &limit,
    );
    if (narrowed.empty()) return .refused;

    const evaluated = eval_arithmetic(
        context,
        root_expression,
        name,
        .{ .limit = &limit, .narrowed = &narrowed },
    ) orelse return .refused;

    if (!Interval.fits(.{ .interval = &evaluated, .limit = &limit })) return .refused;
    return parent_outcome;
}

fn integer_interval(typed: []const u8) ?Interval {
    assert(typed.len <= std.math.maxInt(u32));
    if (typed.len > 0) assert(!std.ascii.isWhitespace(typed[0]));

    if (!integer_type(typed)) return null;
    if (std.mem.eql(u8, typed, "usize")) return .{ .high = std.math.maxInt(u32), .low = 0 };

    if (std.mem.eql(u8, typed, "isize")) {
        return .{ .high = std.math.maxInt(i32), .low = std.math.minInt(i32) };
    }

    if (typed.len < 2) return null;

    if (typed[0] != 'u') {
        if (typed[0] != 'i') return null;
    }

    const bits = std.fmt.parseInt(u8, typed[1..], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    if (bits == 0) return null;
    if (bits > 128) return null;

    if (typed[0] == 'u') return .{ .high = (@as(i256, 1) << @intCast(bits)) - 1, .low = 0 };

    const half = @as(i256, 1) << @intCast(bits - 1);

    assert(half > 0);

    return .{ .high = half - 1, .low = -half };
}

fn name_mutated_in(context: *const Context, body: ZigView, name: []const u8) bool {
    assert(body.span().end() <= context.source.len);
    assert(name.len > 0);

    var written = domain_lookups.written_in(context, name, body.span());

    for (0..written.remaining()) |_| {
        const index = written.next() orelse break;
        if (!std.mem.eql(u8, context.text(context.tokens[index]), name)) continue;
        if (writes_a_name(context, index)) return true;
    }

    return false;
}

pub fn writes_a_name(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    if (tokens[index].kind != .identifier) return false;
    if (preceded_by_dot(tokens, index)) return false;

    if (index > 0) {
        const before = context.text(tokens[index - 1]);
        if (std.mem.eql(u8, before, "var")) return true;
        if (std.mem.eql(u8, before, "const")) return false;

        const pointer_capture = index >= 2 and std.mem.eql(u8, before, "*");

        if (pointer_capture) {
            if (scan.word_in(&.{ ",", "|" }, context.text(tokens[index - 2]))) return true;
        }
    }

    if (index + 1 >= tokens.len) return false;
    return assignment_operator(context.text(tokens[index + 1]));
}

fn assignment_operator(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    if (text.len > 0) assert(!std.ascii.isWhitespace(text[0]));

    if (text.len == 0) return false;
    if (text[text.len - 1] != '=') return false;
    return !scan.word_in(&.{ "!=", "<=", "==", ">=" }, text);
}

fn arithmetic_root(options: *const struct { body: ZigView, target: ZigView }) ?ZigView {
    assert(options.target.kind() == .identifier_node);
    assert(options.body.index() < options.target.index());

    var current = options.target;
    var saw_arithmetic = false;

    for (0..arithmetic_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (parent.index() <= options.body.index()) break;

        switch (parent.kind()) {
            .add, .mul, .sub => {
                saw_arithmetic = true;
                current = parent;
            },
            .grouped_expression => current = parent,
            else => break,
        }
    }

    return if (saw_arithmetic) current else null;
}

fn is_total_arithmetic_parent(kind: ZigKind) bool {
    assert(kind.is_node());
    assert(kind != .root);

    return switch (kind) {
        .add_sat,
        .add_wrap,
        .assign_add_sat,
        .assign_add_wrap,
        .assign_bit_and,
        .assign_bit_or,
        .assign_bit_xor,
        .assign_mul_sat,
        .assign_mul_wrap,
        .assign_sub_sat,
        .assign_sub_wrap,
        .bang_equal_node,
        .bit_and,
        .bit_or,
        .bit_xor,
        .@"break",
        .equal_equal_node,
        .greater_or_equal,
        .greater_than,
        .less_or_equal,
        .less_than,
        .mul_sat,
        .mul_wrap,
        .@"return",
        .sub_sat,
        .sub_wrap,
        => true,
        else => false,
    };
}

fn arithmetic_parent_outcome(
    context: *const Context,
    body: View,
    root_expression: ZigView,
    name: []const u8,
) ArithmeticOutcome {
    assert(body.span().end() <= context.source.len);
    assert(root_expression.span().end() <= context.source.len);
    assert(name.len > 0);

    var current = root_expression;

    for (0..8) |_| {
        const parent = current.parent() orelse return .refused;
        if (parent.index() < body.zig.index()) return .refused;

        const kind = parent.kind();
        if (is_total_arithmetic_parent(kind)) return .total;

        switch (kind) {
            .var_decl => return declaration_alias_outcome(context, parent),
            .struct_init, .struct_init_dot => return struct_init_outcome(context, body, current),
            .@"if", .@"orelse" => {
                const first = parent.child_first() orelse return .refused;
                if (first.index() == current.index()) return .refused;

                current = parent;
            },
            .switch_case => {
                current = switch_case_parent(&.{ .arm = parent, .child = current }) orelse
                    return .refused;
            },
            .grouped_expression => current = parent,
            .assign => return assign_target_outcome(
                context,
                body,
                &.{ .assign = parent, .rhs = current },
                name,
            ),
            .shl, .shr => {
                const first = parent.child_first() orelse return .refused;
                return if (first.index() == current.index()) .total else .refused;
            },
            .builtin_call => {
                const next = builtin_parent_step(
                    context,
                    &.{ .call_view = parent, .child = current },
                ) orelse return .refused;
                if (next.index() == current.index()) return .total;

                current = next;
            },
            else => return .refused,
        }
    }

    return .refused;
}

fn declaration_alias_outcome(context: *const Context, parent: ZigView) ArithmeticOutcome {
    assert(parent.kind() == .var_decl);
    assert(parent.span().end() <= context.source.len);

    const declaration = parent.as_declaration() orelse return .refused;
    const token = declaration.name_token() orelse return .refused;

    return .{ .aliased = context.front_text(token) };
}

fn struct_init_outcome(context: *const Context, body: View, value: ZigView) ArithmeticOutcome {
    assert(body.span().end() <= context.source.len);
    assert(value.span().end() <= context.source.len);

    const at = value.span().offset;
    if (at >= body.span().end()) return .refused;

    if (remote_domains.returned_record_at_local(context, body, at)) return .{ .recorded = at };
    return .total;
}

fn switch_case_parent(options: *const struct { arm: ZigView, child: ZigView }) ?ZigView {
    assert(options.arm.kind() == .switch_case);
    assert(options.child.index() > options.arm.index());

    const arrow = options.arm.token_first(.arrow) orelse return null;
    if (options.child.token_start() <= arrow) return null;

    const match = options.arm.parent() orelse return null;
    if (match.kind() != .@"switch") return null;

    return match;
}

fn builtin_parent_step(
    context: *const Context,
    options: *const struct { call_view: ZigView, child: ZigView },
) ?ZigView {
    assert(options.call_view.kind() == .builtin_call);
    assert(options.child.span().end() <= context.source.len);

    const call = options.call_view.as_call() orelse return null;
    const token = call.name_token() orelse return null;
    const callee = context.front_text(token);

    if (std.mem.eql(u8, callee, "@as")) {
        var arguments = call.arguments();
        _ = arguments.next() orelse return null;
        const value = arguments.next() orelse return null;
        if (value.index() != options.child.index()) return null;

        return options.call_view;
    }

    if (remote_domains.result_total(callee)) return options.child;
    return null;
}

fn assign_target_outcome(
    context: *const Context,
    body: View,
    options: *const struct { assign: ZigView, rhs: ZigView },
    name: []const u8,
) ArithmeticOutcome {
    assert(body.span().end() <= context.source.len);
    assert(options.assign.kind() == .assign);
    assert(options.rhs.span().end() <= context.source.len);
    assert(name.len > 0);

    var children = options.assign.children();
    const lhs = children.next() orelse return .refused;
    const value = children.next() orelse return .refused;
    if (value.index() != options.rhs.index()) return .refused;

    if (lhs.kind() == .deref) return .total;

    if (lhs.kind() == .field_access) {
        const at = options.rhs.span().offset;
        if (at >= body.span().end()) return .refused;

        if (remote_domains.returned_record_at_local(context, body, at)) {
            return .{ .recorded = at };
        }

        return .total;
    }

    if (lhs.kind() != .identifier_node) return .refused;
    return if (std.mem.eql(u8, lhs.text(context.source), name)) .total else .refused;
}

fn narrowed_interval(
    context: *const Context,
    options: *const struct { body: ZigView, target: ZigView },
    name: []const u8,
    limit: *const Interval,
) Interval {
    assert(options.body.span().end() <= context.source.len);
    assert(options.target.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(limit.low <= limit.high);

    var constraints: Constraints = .empty;
    var child = options.target;

    for (0..64) |_| {
        if (child.index() <= options.body.index()) break;

        const parent = child.parent() orelse break;
        if (parent.index() < options.body.index()) break;

        switch (parent.kind()) {
            .block => collect_block_guards(
                context,
                &.{ .active_child = child, .block = parent },
                name,
                limit,
                &constraints,
            ),
            .@"if" => collect_if_branch(
                context,
                &.{ .active_child = child, .branch = parent },
                name,
                limit,
                &constraints,
            ),
            .switch_case => collect_switch_arm(
                context,
                &.{ .active_child = child, .arm = parent },
                name,
                &constraints,
            ),
            else => {},
        }

        child = parent;
    }

    return constraints.apply(limit);
}

fn apply_constraint(current: *const Interval, item: *const Constraint) Interval {
    assert(current.low <= current.high);
    assert(item.valid());

    return switch (item.*) {
        .include => |*range| Interval.intersect(.{ .left = current, .right = range }),
        .exclude => |*range| blk: {
            assert(range.low <= range.high);

            var next = current.*;

            if (range.low <= next.low) {
                if (range.high >= next.low) next.low = range.high + 1;
            }

            if (range.high >= next.high) {
                if (range.low <= next.high) next.high = range.low - 1;
            }

            break :blk next;
        },
    };
}

fn collect_block_guards(
    context: *const Context,
    options: *const struct { active_child: ZigView, block: ZigView },
    name: []const u8,
    limit: *const Interval,
    constraints: *Constraints,
) void {
    assert(options.block.kind() == .block);
    assert(options.active_child.index() > options.block.index());
    assert(name.len > 0);
    assert(limit.low <= limit.high);

    var narrowing = domain_lookups.narrowing(context, name, .{
        .before = options.active_child.index(),
        .block = options.block.index(),
    });
    var previous = options.block.index();

    for (0..narrowing.remaining()) |_| {
        if (constraints.count == constraint_count_max) break;

        const position = narrowing.next() orelse break;
        if (position == previous) continue;

        previous = position;

        const statement = context.view(position).zig;
        const parent = statement.parent() orelse continue;
        if (parent.index() != options.block.index()) continue;

        const condition = condition_ruled_out(statement) orelse continue;

        collect_condition(context, condition, false, name, limit, constraints);
    }
}

pub fn condition_ruled_out(statement: ZigView) ?ZigView {
    assert(statement.index() < statement.tree.count());

    if (statement.kind() != .@"if") return null;
    if (statement.holds(.else_keyword)) return null;
    if (statement.holds(.pipe)) return null;

    var parts = statement.children();
    const condition = parts.next() orelse return null;
    const then_branch = parts.next() orelse return null;
    if (parts.next() != null) return null;
    if (!branch_always_exits(then_branch)) return null;

    return condition;
}

pub fn branch_always_exits(branch: ZigView) bool {
    assert(branch.index() < branch.tree.count());

    const kind = branch.kind();

    assert(kind.is_node());

    if (is_exit_kind(kind)) return true;
    if (kind != .block) return false;
    if (branch.holds(.colon)) return false;

    const last = branch.children().last() orelse return false;

    return is_exit_kind(last.kind());
}

fn is_exit_kind(kind: ZigKind) bool {
    assert(kind.is_node());
    assert(kind != .root);

    return switch (kind) {
        .@"break", .@"continue", .@"return", .unreachable_literal => true,
        else => false,
    };
}

fn collect_if_branch(
    context: *const Context,
    options: *const struct { active_child: ZigView, branch: ZigView },
    name: []const u8,
    limit: *const Interval,
    constraints: *Constraints,
) void {
    assert(options.branch.kind() == .@"if");
    assert(options.active_child.index() > options.branch.index());
    assert(name.len > 0);
    assert(limit.low <= limit.high);

    if (options.branch.holds(.pipe)) return;

    var parts = options.branch.children();
    const condition = parts.next() orelse return;
    const then_branch = parts.next() orelse return;
    const else_branch = parts.next();

    if (options.active_child.index() == then_branch.index()) {
        collect_condition(context, condition, true, name, limit, constraints);
    } else if (else_branch) |other| {
        if (options.active_child.index() == other.index()) {
            collect_condition(context, condition, false, name, limit, constraints);
        }
    } else {}
}

fn collect_switch_arm(
    context: *const Context,
    options: *const struct { active_child: ZigView, arm: ZigView },
    name: []const u8,
    constraints: *Constraints,
) void {
    assert(options.arm.kind() == .switch_case);
    assert(options.active_child.index() > options.arm.index());
    assert(name.len > 0);

    const arrow = options.arm.token_first(.arrow) orelse return;
    if (options.active_child.token_start() <= arrow) return;

    const match = options.arm.parent() orelse return;
    if (match.kind() != .@"switch") return;

    const subject = unwrap_grouped(match.child_first() orelse return);
    if (subject.kind() != .identifier_node) return;
    if (!std.mem.eql(u8, subject.text(context.source), name)) return;

    if (options.arm.holds(.else_keyword)) {
        collect_switch_else(context, &.{ .arm = options.arm, .match = match }, constraints);

        return;
    }

    collect_switch_patterns(context, options.arm, arrow, constraints);
}

fn collect_switch_patterns(
    context: *const Context,
    arm: ZigView,
    arrow: u32,
    constraints: *Constraints,
) void {
    assert(arm.kind() == .switch_case);
    assert(arrow < arm.token_end());

    var children = arm.children();
    var count: u32 = 0;
    var hull_high: i256 = 0;
    var hull_low: i256 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_end() > arrow) break;

        const item = pattern_interval(context, child) orelse return;

        if (count == 0) {
            hull_high = item.high;
            hull_low = item.low;
        } else {
            hull_high = @max(hull_high, item.high);
            hull_low = @min(hull_low, item.low);
        }

        count += 1;
    }

    if (count == 0) return;

    constraints.add(&.{ .include = .{ .high = hull_high, .low = hull_low } });
}

fn collect_switch_else(
    context: *const Context,
    options: *const struct { arm: ZigView, match: ZigView },
    constraints: *Constraints,
) void {
    assert(options.match.kind() == .@"switch");
    assert(options.arm.kind() == .switch_case);

    var cases = options.match.children_of(.switch_case);

    for (0..cases.remaining) |_| {
        if (constraints.count == constraint_count_max) break;

        const sibling = cases.next() orelse break;
        if (sibling.index() == options.arm.index()) continue;
        if (sibling.holds(.else_keyword)) continue;

        const arrow = sibling.token_first(.arrow) orelse continue;
        var patterns = sibling.children();

        for (0..patterns.remaining) |_| {
            const pattern = patterns.next() orelse break;
            if (pattern.token_end() > arrow) break;

            const item = pattern_interval(context, pattern) orelse continue;

            constraints.add(&.{ .exclude = item });
        }
    }
}

fn pattern_interval(context: *const Context, pattern: ZigView) ?Interval {
    assert(pattern.span().end() <= context.source.len);

    const inner = unwrap_grouped(pattern);

    assert(inner.span().end() <= context.source.len);

    if (inner.kind() == .switch_range) {
        var children = inner.children();
        const first = children.next() orelse return null;
        const second = children.next() orelse return null;
        if (children.next() != null) return null;

        const low = eval_literal_node(context, first) orelse return null;
        const high = eval_literal_node(context, second) orelse return null;
        if (low > high) return null;

        return .{ .high = high, .low = low };
    }

    const value = eval_literal_node(context, inner) orelse return null;

    return .{ .high = value, .low = value };
}

fn collect_condition(
    context: *const Context,
    root: ZigView,
    positive_initial: bool,
    name: []const u8,
    limit: *const Interval,
    constraints: *Constraints,
) void {
    assert(root.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(limit.low <= limit.high);

    var comparisons: Comparisons = .of(root, positive_initial);

    for (0..Comparisons.step_max) |_| {
        const frame = comparisons.next() orelse break;
        const found = comparison_constraint(context, frame.node, frame.positive, name, limit);

        if (found) |item| constraints.add(&item);
    }
}

pub fn compares_with_a_literal(context: *const Context, node: ZigView, name: []const u8) bool {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    const limit: Interval = .{ .high = 0, .low = 0 };

    return comparison_constraint(context, node, false, name, &limit) != null;
}

fn push_binary_children(
    node: ZigView,
    positive: bool,
    stack: *[16]CondFrame,
    count: *u32,
) void {
    assert(count.* <= stack.len);
    assert(node.kind() == .bool_and or node.kind() == .bool_or);

    var children = node.children();
    const left = children.next() orelse return;
    const right = children.next() orelse return;
    if (children.next() != null) return;
    if (count.* + 2 > stack.len) return;

    stack[count.*] = .{ .node = right, .positive = positive };
    stack[count.* + 1] = .{ .node = left, .positive = positive };
    count.* += 2;
}

fn comparison_constraint(
    context: *const Context,
    node: ZigView,
    positive: bool,
    name: []const u8,
    limit: *const Interval,
) ?Constraint {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(limit.low <= limit.high);

    var children = node.children();
    const left = unwrap_grouped(children.next() orelse return null);
    const right = unwrap_grouped(children.next() orelse return null);
    if (children.next() != null) return null;

    const left_match = left.kind() == .identifier_node and
        std.mem.eql(u8, left.text(context.source), name);

    const right_match = right.kind() == .identifier_node and
        std.mem.eql(u8, right.text(context.source), name);

    var operator = node.kind();
    var value: i256 = 0;

    if (left_match) {
        value = eval_literal_node(context, right) orelse return null;
    } else if (right_match) {
        value = eval_literal_node(context, left) orelse return null;
        operator = flip_comparison(operator);
    } else {
        return null;
    }

    if (!positive) operator = negate_comparison(operator);

    return switch (operator) {
        .equal_equal_node => .{ .include = .{ .high = value, .low = value } },
        .bang_equal_node => .{ .exclude = .{ .high = value, .low = value } },
        .less_than => .{ .include = .{ .high = value - 1, .low = limit.low } },
        .less_or_equal => .{ .include = .{ .high = value, .low = limit.low } },
        .greater_than => .{ .include = .{ .high = limit.high, .low = value + 1 } },
        .greater_or_equal => .{ .include = .{ .high = limit.high, .low = value } },
        else => null,
    };
}

fn flip_comparison(kind: ZigKind) ZigKind {
    assert(kind.is_node());

    const flipped: ZigKind = switch (kind) {
        .less_than => .greater_than,
        .less_or_equal => .greater_or_equal,
        .greater_than => .less_than,
        .greater_or_equal => .less_or_equal,
        else => kind,
    };

    assert(flipped.is_node());

    return flipped;
}

fn negate_comparison(kind: ZigKind) ZigKind {
    assert(kind.is_node());

    const negated: ZigKind = switch (kind) {
        .equal_equal_node => .bang_equal_node,
        .bang_equal_node => .equal_equal_node,
        .less_than => .greater_or_equal,
        .less_or_equal => .greater_than,
        .greater_than => .less_or_equal,
        .greater_or_equal => .less_than,
        else => kind,
    };

    assert(negated.is_node());

    return negated;
}

fn eval_arithmetic(
    context: *const Context,
    root_expression: ZigView,
    name: []const u8,
    options: struct { limit: *const Interval, narrowed: *const Interval },
) ?Interval {
    assert(root_expression.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(options.narrowed.low <= options.narrowed.high);
    assert(options.limit.low <= options.limit.high);

    var frames: [arithmetic_depth_max]EvalFrame = undefined;
    var values: [arithmetic_depth_max]Interval = undefined;
    var frame_count: u32 = 1;
    var value_count: u32 = 0;

    frames[0] = .{ .expanded = false, .node = root_expression };

    for (0..eval_step_max) |_| {
        if (frame_count == 0) break;

        frame_count -= 1;

        const frame = frames[frame_count];
        const current = unwrap_grouped(frame.node);

        if (frame.expanded) {
            if (!reduce_binary(current.kind(), options.limit, &values, &value_count)) return null;

            continue;
        }

        switch (current.kind()) {
            .add, .mul, .sub => {
                if (!expand_binary(current, &frames, &frame_count)) return null;

                continue;
            },
            else => {},
        }

        const leaf = eval_leaf(context, current, name, options.narrowed) orelse return null;
        if (value_count == values.len) return null;

        values[value_count] = leaf;
        value_count += 1;
    }

    if (frame_count != 0) return null;
    if (value_count != 1) return null;
    return values[0];
}

fn expand_binary(
    node: ZigView,
    frames: *[arithmetic_depth_max]EvalFrame,
    frame_count: *u32,
) bool {
    assert(frame_count.* <= frames.len);
    assert(node.kind() == .add or node.kind() == .mul or node.kind() == .sub);

    if (frame_count.* + 3 > frames.len) return false;

    var children = node.children();
    const left = children.next() orelse return false;
    const right = children.next() orelse return false;
    if (children.next() != null) return false;

    frames[frame_count.*] = .{ .expanded = true, .node = node };
    frames[frame_count.* + 1] = .{ .expanded = false, .node = right };
    frames[frame_count.* + 2] = .{ .expanded = false, .node = left };
    frame_count.* += 3;

    return true;
}

fn reduce_binary(
    kind: ZigKind,
    limit: *const Interval,
    values: *[arithmetic_depth_max]Interval,
    value_count: *u32,
) bool {
    assert(kind.is_node());
    assert(value_count.* <= values.len);
    assert(limit.low <= limit.high);

    if (value_count.* < 2) return false;

    const right = values[value_count.* - 1];
    const left = values[value_count.* - 2];
    const combined = combine_interval(.{ .left = &left, .right = &right }, kind) orelse
        return false;
    if (!Interval.fits(.{ .interval = &combined, .limit = limit })) return false;

    values[value_count.* - 2] = combined;
    value_count.* -= 1;

    return true;
}

fn eval_leaf(
    context: *const Context,
    node: ZigView,
    name: []const u8,
    narrowed: *const Interval,
) ?Interval {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(narrowed.low <= narrowed.high);

    if (node.kind() == .identifier_node) {
        return if (std.mem.eql(u8, node.text(context.source), name)) narrowed.* else null;
    }

    const value = eval_literal_node(context, node) orelse return null;

    return .{ .high = value, .low = value };
}

fn combine_interval(
    options: struct { left: *const Interval, right: *const Interval },
    kind: ZigKind,
) ?Interval {
    assert(options.left.low <= options.left.high);
    assert(kind.is_node());
    assert(options.right.low <= options.right.high);

    if (kind == .add) {
        const low = @addWithOverflow(options.left.low, options.right.low);
        const high = @addWithOverflow(options.left.high, options.right.high);
        if ((low[1] | high[1]) != 0) return null;
        return .{ .high = high[0], .low = low[0] };
    }

    if (kind == .sub) {
        const low = @subWithOverflow(options.left.low, options.right.high);
        const high = @subWithOverflow(options.left.high, options.right.low);
        if ((low[1] | high[1]) != 0) return null;
        return .{ .high = high[0], .low = low[0] };
    }

    if (kind != .mul) return null;

    const low_low = @mulWithOverflow(options.left.low, options.right.low);
    const low_high = @mulWithOverflow(options.left.low, options.right.high);
    const high_low = @mulWithOverflow(options.left.high, options.right.low);
    const high_high = @mulWithOverflow(options.left.high, options.right.high);
    if ((low_low[1] | low_high[1] | high_low[1] | high_high[1]) != 0) return null;

    return .{
        .high = @max(low_low[0], low_high[0], high_low[0], high_high[0]),
        .low = @min(low_low[0], low_high[0], high_low[0], high_high[0]),
    };
}

fn eval_literal_node(context: *const Context, node: ZigView) ?i256 {
    assert(node.span().end() <= context.source.len);

    const current = unwrap_grouped(node);

    assert(current.span().end() <= context.source.len);

    if (current.kind() == .negation) {
        const operand = unwrap_grouped(current.child_first() orelse return null);
        const positive = eval_positive_literal(context, operand) orelse return null;
        const negated = -positive;

        assert(negated <= 0);

        return negated;
    }

    return eval_positive_literal(context, current);
}

fn eval_positive_literal(context: *const Context, node: ZigView) ?i256 {
    assert(node.span().end() <= context.source.len);

    const text = node.text(context.source);
    if (text.len == 0) return null;

    assert(text.len <= context.source.len);

    if (node.kind() == .char_literal) return char_literal_value(text);
    if (node.kind() == .number_literal) return int_literal_value(text);
    return null;
}

fn char_literal_value(text: []const u8) ?i256 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return null;
    if (text[0] != '\'') return null;
    if (text[text.len - 1] != '\'') return null;
    if (text[1] == 0) return null;

    if (text[1] != '\\') {
        const inner = text[1 .. text.len - 1];

        const length = std.unicode.utf8ByteSequenceLength(inner[0]) catch |err| switch (err) {
            error.Utf8InvalidStartByte => return null,
        };

        if (inner.len != length) return null;
    }

    return switch (std.zig.string_literal.parseCharLiteral(text)) {
        .success => |codepoint| codepoint,
        .failure => null,
    };
}

fn int_literal_value(text: []const u8) ?i256 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const parsed = std.fmt.parseUnsigned(u128, text, 0) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    return parsed;
}

pub fn unwrap_grouped(initial: ZigView) ZigView {
    assert(initial.index() < initial.tree.count());

    var current = initial;

    for (0..8) |_| {
        if (current.kind() != .grouped_expression) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= initial.index());

    return current;
}

pub fn compiler_checks_format(
    context: *const Context,
    body: View,
    parameter: Parameter,
) bool {
    assert(body.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    const position = parameter.name orelse return false;
    const name = context.front_text(position);
    const first = context.lexer_index_from(context.front_token(position).offset);
    if (first == 0) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[first - 1]), "comptime")) return false;

    const tokens = context.tokens_in(body.span());
    var uses: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (preceded_by_dot(tokens, index)) continue;
        if (std.mem.eql(u8, context.text(token), name)) uses += 1;
    }

    var calls = body_views(context, .call, body);
    var checked: u32 = 0;

    for (0..calls.remaining) |_| {
        const node = calls.next() orelse break;
        if (!body.span().contains(node.span().offset)) continue;

        const call = node.as_call() orelse continue;
        const callee_text = callee_written(context, call) orelse continue;
        if (!remote_domains.is_print_call_local(context, call, callee_text)) continue;

        var arguments = call.arguments();

        for (0..arguments.remaining) |_| {
            const argument = arguments.next() orelse break;
            const count = format_concat_count(context, argument, name);
            if (count == 0) continue;
            if (arguments.next() != null) checked += count;

            break;
        }
    }

    if (uses == 0) return false;
    return uses == checked;
}

fn format_concat_count(context: *const Context, argument: View, name: []const u8) u32 {
    assert(argument.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(argument.span());
    var count: u32 = 0;
    var operand: u32 = 0;
    var mentioned = false;

    for (tokens, 0..) |token, index| {
        if (!scylla.Token.is_significant(token.kind)) continue;

        if (std.mem.eql(u8, context.text(token), "++")) {
            if (mentioned) {
                if (operand != 1) return 0;

                count += 1;
            }

            mentioned = false;
            operand = 0;

            continue;
        }

        operand += 1;

        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (!preceded_by_dot(tokens, index)) mentioned = true;
    }

    if (mentioned) {
        if (operand != 1) return 0;

        count += 1;
    }

    assert(count <= tokens.len);

    return count;
}

pub fn formats_arguments(
    context: *const Context,
    function: Function,
    forward: *const remote_domains.Forward,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (forward.position == 0) return false;
    if (!std.mem.eql(u8, parameter_type_of(context, function, name), "anytype")) return false;

    var arguments = forward.call.arguments();
    var previous: ?View = null;

    for (0..forward.position) |_| previous = arguments.next();

    const format = previous orelse return false;
    if (remote_domains.names_a_print(forward.callee)) return true;

    const tokens = context.tokens_in(format.span());
    if (tokens.len == 0) return false;
    if (tokens.len % 2 == 0) return false;

    for (tokens, 0..) |token, index| {
        if (index % 2 == 1) {
            if (!std.mem.eql(u8, context.text(token), "++")) return false;

            continue;
        }

        if (token.kind == .string) continue;
        if (token.kind != .identifier) return false;

        const part = context.text(token);
        if (!std.mem.eql(u8, parameter_type_of(context, function, part), "[]const u8")) {
            return false;
        }

        if (!comptime_parameter(context, function, part)) return false;
    }

    return true;
}

fn comptime_parameter(context: *const Context, function: Function, name: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return false;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const first = context.lexer_index_from(context.front_token(position).offset);
        if (first == 0) return false;

        return std.mem.eql(u8, context.text(context.tokens[first - 1]), "comptime");
    }

    return false;
}

pub fn body_views(context: *const Context, category: View.Category, body: View) Context.Views {
    assert(category != .file);
    assert(body.span().end() <= context.source.len);

    const positions = context.front.nodes_of(category);
    const first = position_from(context, positions, body.span().offset);
    const after = position_from(context, positions, body.span().end());

    assert(first <= after);
    assert(after <= positions.len);

    return .{
        .front = context.front,
        .positions = positions[first..after],
        .remaining = @intCast(after - first),
    };
}

fn position_from(context: *const Context, positions: []const u32, offset: u32) u32 {
    assert(offset <= context.source.len);
    assert(positions.len <= context.front.node_count());

    var first: u32 = 0;
    var after: u32 = @intCast(positions.len);

    for (0..33) |_| {
        if (first == after) break;

        const middle = first + @divTrunc(after - first, 2);

        if (context.view(positions[middle]).span().offset < offset) {
            first = middle + 1;
        } else {
            after = middle;
        }
    }

    assert(first == after);

    return first;
}

pub fn optional_unwrap_proven(
    context: *const Context,
    body: View,
    name: []const u8,
    target_offset: u32,
) bool {
    assert(body.span().end() <= context.source.len);
    assert(name.len > 0);
    assert(target_offset <= context.source.len);

    if (context.front.language != .zig) return false;

    const place: domain_lookups.Place = .{ .body = body, .offset = target_offset };
    if (domain_lookups.rules_out_null(context, name, place)) return true;

    var branches = branches_around(context, body, target_offset);

    for (0..branches.remaining) |_| {
        const statement = branches.next() orelse break;
        if (statement.span().offset == target_offset) continue;

        const condition = branch_condition(context, statement) orelse continue;

        if (branch_contains_proven_unwrap(
            context,
            statement,
            &.{ .condition = condition, .name = name, .offset = target_offset },
        )) return true;
    }

    return expression_proves_not_null(context, body, name, target_offset);
}

fn branches_around(context: *const Context, body: View, offset: u32) Holders {
    assert(body.span().end() <= context.source.len);
    assert(offset <= context.source.len);

    return .{
        .category = .branch,
        .current = context.front.enclosing(.branch, offset),
        .offset_min = body.span().offset,
        .remaining = context.front.node_count(),
    };
}

fn expression_proves_not_null(
    context: *const Context,
    body: View,
    name: []const u8,
    target_offset: u32,
) bool {
    assert(target_offset <= context.source.len);
    assert(name.len > 0);
    assert(body.span().end() <= context.source.len);

    const first = context.lexer_index_from(body.span().offset);
    var cursor = context.lexer_index_from(target_offset);
    var depth: u32 = 0;
    var end = target_offset;

    for (0..expression_scan_max) |_| {
        if (cursor <= first) return false;

        cursor -= 1;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (scan.word_in(&.{ ")", "]", "}" }, text)) depth += 1;

        if (scan.word_in(&.{ "(", "[", "{", ";", ",", "=", "return" }, text)) {
            if (depth > 0) {
                const opens = scan.word_in(&.{ "(", "[", "{" }, text);
                if (opens) depth -= 1;

                continue;
            }

            if (condition_prefix_proves_not_null(&.{
                .name = name,
                .prefix = context.source[token.end()..end],
            })) {
                return true;
            }

            if (!std.mem.eql(u8, text, "(")) return false;

            end = token.offset;
        }
    }

    return false;
}

fn branch_contains_proven_unwrap(
    context: *const Context,
    statement: View,
    options: *const struct { condition: []const u8, name: []const u8, offset: u32 },
) bool {
    assert(statement == .zig);
    assert(options.name.len > 0);

    const parsed = statement.zig.as_statement() orelse return false;

    if (parsed.body()) |then_body| {
        if (then_body.span().contains(options.offset)) {
            return condition_proves_not_null(&.{
                .condition = options.condition,
                .name = options.name,
            });
        }
    }

    if (parsed.else_branch()) |else_body| {
        if (else_body.span().contains(options.offset)) {
            return condition_proves_null_on_true(&.{
                .condition = options.condition,
                .name = options.name,
            });
        }
    }

    const base = @intFromPtr(context.source.ptr);
    const cond_start = @intFromPtr(options.condition.ptr) - base;
    if (options.offset <= cond_start) return false;

    const relative = options.offset - cond_start;
    if (relative >= options.condition.len) return false;

    return condition_prefix_proves_not_null(&.{
        .name = options.name,
        .prefix = options.condition[0..relative],
    });
}

fn condition_proves_not_null(
    options: *const struct { condition: []const u8, name: []const u8 },
) bool {
    assert(options.name.len > 0);
    assert(options.condition.len <= std.math.maxInt(u32));

    const trimmed = peel_text_parens(options.condition);
    if (trimmed.len == 0) return false;
    if (has_top_level_keyword(&.{ .text = trimmed, .word = "or" })) return false;

    var start: usize = 0;

    for (0..trimmed.len + 1) |_| {
        const split = find_top_level_keyword(start, &.{ .text = trimmed, .word = "and" });
        const end = split orelse trimmed.len;
        const part = peel_text_parens(trimmed[start..end]);

        if (is_null_comparison(&.{ .name = options.name, .operator = "!=", .text = part })) {
            return true;
        }

        const next = split orelse return false;

        start = next + "and".len;
    }

    return false;
}

fn condition_prefix_proves_not_null(
    options: *const struct { name: []const u8, prefix: []const u8 },
) bool {
    assert(options.name.len > 0);
    assert(options.prefix.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (0..options.prefix.len + 1) |_| {
        const split = find_top_level_keyword(start, &.{
            .text = options.prefix,
            .word = "or",
        }) orelse break;

        const part = peel_text_parens(options.prefix[start..split]);

        if (is_null_comparison(&.{ .name = options.name, .operator = "==", .text = part })) {
            return true;
        }

        start = split + "or".len;
    }

    for (0..options.prefix.len + 1) |_| {
        const split = find_top_level_keyword(start, &.{
            .text = options.prefix,
            .word = "and",
        }) orelse return false;

        const part = peel_text_parens(options.prefix[start..split]);

        if (is_null_comparison(&.{ .name = options.name, .operator = "!=", .text = part })) {
            return true;
        }

        start = split + "and".len;
    }

    return false;
}

fn condition_proves_null_on_true(
    options: *const struct { condition: []const u8, name: []const u8 },
) bool {
    assert(options.name.len > 0);
    assert(options.condition.len <= std.math.maxInt(u32));

    var names: NullNames = .of(options.condition);

    for (0..options.condition.len + 1) |_| {
        const found = names.next() orelse return false;
        if (std.mem.eql(u8, found, options.name)) return true;
    }

    return false;
}

fn peel_text_parens(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var current = without_edge_comments(raw);

    for (0..8) |_| {
        if (current.len < 2) break;
        if (!wrapped_in_parens(current)) break;

        current = without_edge_comments(current[1 .. current.len - 1]);
    }

    return current;
}

fn wrapped_in_parens(text: []const u8) bool {
    assert(text.len >= 2);

    if (text[0] != '(') return false;
    if (text[text.len - 1] != ')') return false;

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(' => depth += 1,
            ')' => depth -|= 1,
            else => continue,
        }

        if (depth == 0) return index + 1 == text.len;
    }

    return false;
}

fn without_edge_comments(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var current = scan.trim_ascii(raw);

    for (0..raw.len + 1) |_| {
        const line_start = if (std.mem.findScalarLast(u8, current, '\n')) |at| at + 1 else 0;

        if (std.mem.startsWith(u8, current, comment_lead)) {
            const line_end = std.mem.findScalar(u8, current, '\n') orelse return "";

            current = scan.trim_ascii(current[line_end..]);
        } else if (comment_start(current[line_start..])) |at| {
            current = scan.trim_ascii(current[0 .. line_start + at]);
        } else {
            return current;
        }
    }

    return current;
}

fn comment_start(line: []const u8) ?usize {
    assert(line.len <= std.math.maxInt(u32));

    var index: usize = 0;

    for (0..line.len) |_| {
        if (index >= line.len) break;
        if (std.mem.startsWith(u8, line[index..], comment_lead)) return index;

        index = past_quoted(line, index) orelse index + 1;
    }

    return null;
}

fn past_quoted(text: []const u8, start: usize) ?usize {
    assert(start < text.len);
    assert(text.len <= std.math.maxInt(u32));

    const quote = text[start];
    if (std.mem.findScalar(u8, "\"'", quote) == null) return null;

    var index = start + 1;

    for (start + 1..text.len) |_| {
        if (index >= text.len) break;
        if (text[index] == quote) break;

        index += if (text[index] == '\\') 2 else 1;
    }

    const past = @min(index + 1, text.len);

    assert(past > start);

    return past;
}

fn has_top_level_keyword(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    return find_top_level_keyword(0, &.{ .text = options.text, .word = options.word }) != null;
}

fn find_top_level_keyword(
    from: usize,
    options: *const struct { text: []const u8, word: []const u8 },
) ?usize {
    assert(options.word.len > 0);
    assert(from <= options.text.len);

    var depth: u32 = 0;
    var index = from;

    for (0..options.text.len - from) |_| {
        if (index >= options.text.len) break;

        const byte = options.text[index];

        if (std.mem.startsWith(u8, options.text[index..], comment_lead)) {
            index = std.mem.findScalarPos(u8, options.text, index, '\n') orelse options.text.len;

            continue;
        }

        if (past_quoted(options.text, index)) |past| {
            index = past;

            continue;
        }

        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => if (depth == 0) {
                if (word_stands_at(index, &.{ .text = options.text, .word = options.word })) {
                    return index;
                }
            },
        }

        index += 1;
    }

    return null;
}

fn word_stands_at(
    index: usize,
    options: *const struct { text: []const u8, word: []const u8 },
) bool {
    assert(index < options.text.len);
    assert(options.word.len > 0);

    if (!std.mem.startsWith(u8, options.text[index..], options.word)) return false;

    if (index > 0) {
        if (scan.is_identifier_part(options.text[index - 1])) return false;
    }

    const end = index + options.word.len;

    return end == options.text.len or !scan.is_identifier_part(options.text[end]);
}

fn is_null_comparison(
    options: *const struct { name: []const u8, operator: []const u8, text: []const u8 },
) bool {
    assert(options.name.len > 0);
    assert(options.operator.len == 2);
    assert(options.text.len <= std.math.maxInt(u32));

    const found = name_compared_with_null(&.{
        .operator = options.operator,
        .text = options.text,
    }) orelse return false;

    return std.mem.eql(u8, found, options.name);
}

fn name_compared_with_null(
    options: *const struct { operator: []const u8, text: []const u8 },
) ?[]const u8 {
    assert(options.operator.len == 2);
    assert(options.text.len <= std.math.maxInt(u32));

    const text = options.text;
    if (text.len <= options.operator.len) return null;

    const found = std.mem.find(u8, text, options.operator) orelse return null;
    const left = peel_text_parens(text[0..found]);
    const right = peel_text_parens(text[found + options.operator.len ..]);
    if (std.mem.eql(u8, right, "null")) return left;
    return if (std.mem.eql(u8, left, "null")) right else null;
}

pub fn counter_subscript_end(context: *const Context, body: View, path: FieldPath) ?u32 {
    const tokens = context.code_tokens;

    assert(path.first <= path.last);
    assert(path.last < tokens.len);
    assert(body.span().end() <= context.source.len);

    const last = path.last;
    if (last + 3 >= tokens.len) return null;
    if (!std.mem.eql(u8, context.code_text(last + 1), "[")) return null;
    if (tokens[last + 2].kind != .identifier) return null;

    const counter = context.code_text(last + 2);
    const lowered = counter_lowered(context, last + 3) orelse return null;
    const open = loop_body_open(context, body, &.{ .counter = counter, .path = path });

    const proven = counter_proven(context, &.{
        .counter = counter,
        .index = path.first,
        .minimum = lowered,
        .open = open orelse return null,
    });

    if (!proven) return null;

    const end = if (lowered == 0) last + 3 else last + 5;

    assert(end < tokens.len);

    return end;
}

fn counter_lowered(context: *const Context, position: u32) ?u64 {
    const tokens = context.code_tokens;

    assert(position < tokens.len);

    if (std.mem.eql(u8, context.code_text(position), "]")) return 0;
    if (!std.mem.eql(u8, context.code_text(position), "-")) return null;
    if (position + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, context.code_text(position + 2), "]")) return null;

    const lowered = decimal_of(context.code_text(position + 1)) orelse return null;

    assert(lowered < std.math.maxInt(u64));

    return lowered;
}

fn decimal_of(text: []const u8) ?u64 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return null;

    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }

    const value = std.fmt.parseInt(u64, text, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    if (value == std.math.maxInt(u64)) return null;

    return value;
}

fn loop_body_open(
    context: *const Context,
    body: View,
    options: *const struct { counter: []const u8, path: FieldPath },
) ?u32 {
    const tokens = context.code_tokens;

    assert(body.span().end() <= context.source.len);
    assert(options.path.last < tokens.len);
    assert(options.counter.len > 0);

    var current = context.front.enclosing(.loop, tokens[options.path.first].offset);
    var found: ?u32 = null;

    for (0..context.front.node_count()) |_| {
        const loop = current orelse break;
        if (loop.span().offset < body.span().offset) break;

        const header: LoopHeader = .{
            .counter = options.counter,
            .path = options.path,
            .start = remote_domains.token_index_at(tokens, loop.span().offset),
        };

        if (for_loop_open(context, &header) orelse while_loop_open(context, &header)) |open| {
            found = open;
        }

        current = loop.ancestor_of(.loop);
    }

    return found;
}

fn for_loop_open(context: *const Context, header: *const LoopHeader) ?u32 {
    const tokens = context.code_tokens;

    assert(header.start < tokens.len);
    assert(header.path.last < tokens.len);
    assert(header.counter.len > 0);

    const limit = header.path.first;
    const inlined = std.mem.eql(u8, context.code_text(header.start), "inline");
    const first = header.start + @intFromBool(inlined);
    if (first >= limit) return null;

    const objects = spelled_significant_at(
        context,
        .{ .limit = limit, .start = first },
        &.{ "for", "(" },
    ) orelse return null;
    const counted = counted_loop(context, header, objects) orelse return null;
    const captures = spelled_significant_at(
        context,
        .{ .limit = limit, .start = counted.close },
        &.{ ")", "|" },
    ) orelse return null;
    const bar = capture_bar(context, header, .{
        .position = counted.position,
        .start = captures,
    }) orelse return null;

    if (next_significant_front(tokens, .{ .limit = limit, .start = bar + 1 })) |open| {
        if (std.mem.eql(u8, context.code_text(open), "{")) {
            assert(open < limit);

            return open;
        }
    }

    assert(bar < limit);

    return bar;
}

fn counted_loop(context: *const Context, header: *const LoopHeader, start: u32) ?CountedLoop {
    assert(start <= header.path.first);
    assert(header.path.last < context.code_tokens.len);

    var cursor = start;
    var depth: u32 = 0;
    var listed = false;
    var opening = true;
    var position: u32 = 0;
    var counted: ?u32 = null;

    while (cursor < header.path.first) : (cursor += 1) {
        const text = context.code_text(cursor);
        const starts = opening and depth == 0;

        if (starts) {
            if (path_spelled_at(context, cursor, header.path)) |last| {
                const after = context.code_text(last + 1);

                if (scan.word_in(&.{ ")", "," }, after)) listed = true;
            }

            if (spelled_at(context, cursor, &.{ "0", ".." })) {
                const after = context.code_text(cursor + 2);

                if (scan.word_in(&.{ ")", "," }, after)) counted = position;
            }
        }

        opening = false;

        if (scan.word_in(&.{ "(", "[", "{" }, text)) depth += 1;

        if (depth == 0) {
            if (std.mem.eql(u8, text, ",")) {
                opening = true;
                position += 1;
            }

            if (std.mem.eql(u8, text, ")")) {
                if (!listed) return null;
                return .{ .close = cursor, .position = counted orelse return null };
            }

            continue;
        }

        if (scan.word_in(&.{ ")", "]", "}" }, text)) depth -= 1;
    }

    return null;
}

fn capture_bar(
    context: *const Context,
    header: *const LoopHeader,
    options: struct { position: u32, start: u32 },
) ?u32 {
    assert(options.start <= header.path.first);
    assert(header.counter.len > 0);

    var found = false;
    var position: u32 = 0;

    for (options.start..header.path.first) |index| {
        const at: u32 = @intCast(index);
        const text = context.code_text(at);

        if (std.mem.eql(u8, text, "|")) return if (found) at else null;

        if (std.mem.eql(u8, text, ",")) {
            position += 1;

            continue;
        }

        if (position == options.position) {
            if (std.mem.eql(u8, text, header.counter)) found = true;
        }
    }

    return null;
}

fn path_spelled_at(context: *const Context, position: u32, path: FieldPath) ?u32 {
    const tokens = context.code_tokens;

    assert(path.first <= path.last);
    assert(path.last < tokens.len);
    assert(position < tokens.len);

    const count = path.last - path.first;
    if (position + count + 1 >= tokens.len) return null;

    for (0..count + 1) |offset| {
        const step: u32 = @intCast(offset);
        const expected = context.code_text(path.first + step);
        if (!std.mem.eql(u8, context.code_text(position + step), expected)) return null;
    }

    const last = position + count;

    assert(last < tokens.len);

    return last;
}

fn path_text(context: *const Context, path: FieldPath) []const u8 {
    const tokens = context.code_tokens;

    assert(path.first <= path.last);
    assert(path.last < tokens.len);

    return context.source[tokens[path.first].offset..tokens[path.last].end()];
}

fn while_loop_open(context: *const Context, header: *const LoopHeader) ?u32 {
    const tokens = context.code_tokens;

    assert(header.start < tokens.len);
    assert(header.path.last < tokens.len);
    assert(header.counter.len > 0);

    const limit = header.path.first;
    var cursor = while_header_end(context, header) orelse return null;

    if (next_significant_front(tokens, .{ .limit = limit, .start = cursor })) |colon| {
        if (std.mem.eql(u8, context.code_text(colon), ":")) {
            const paren = next_significant_front(
                tokens,
                .{ .limit = limit, .start = colon + 1 },
            ) orelse return null;
            if (!std.mem.eql(u8, context.code_text(paren), "(")) return null;

            const open = context.lexer_index_from(tokens[paren].offset);
            const close = context.pairs.partner_of(open) orelse return null;

            cursor = remote_domains.token_index_at(tokens, context.tokens[close].end());
        }
    }

    if (cursor == 0) return null;
    if (cursor >= limit) return null;

    if (next_significant_front(tokens, .{ .limit = limit, .start = cursor })) |open| {
        if (std.mem.eql(u8, context.code_text(open), "{")) {
            assert(open < limit);

            return open;
        }
    }

    const before = cursor - 1;

    assert(before < limit);

    return before;
}

fn while_header_end(context: *const Context, header: *const LoopHeader) ?u32 {
    assert(header.counter.len > 0);
    assert(header.path.last < context.code_tokens.len);

    const limit = header.path.first;
    const start = spelled_significant_at(
        context,
        .{ .limit = limit, .start = header.start },
        &.{ "while", "(" },
    ) orelse return null;

    if (spelled_significant_at(
        context,
        .{ .limit = limit, .start = start },
        &.{ header.counter, "<" },
    )) |length| {
        const last = path_spelled_at(context, length, header.path) orelse return null;
        if (last + 1 > limit) return null;

        return spelled_significant_at(
            context,
            .{ .limit = limit, .start = last + 1 },
            &.{ ".", "len", ")" },
        );
    }

    const last = path_spelled_at(context, start, header.path) orelse return null;
    if (last + 1 > limit) return null;

    return spelled_significant_at(
        context,
        .{ .limit = limit, .start = last + 1 },
        &.{ ".", "len", ">", header.counter, ")" },
    );
}

fn counter_proven(context: *const Context, options: *const CounterQuery) bool {
    const tokens = context.code_tokens;

    assert(options.open < options.index);
    assert(options.index < tokens.len);
    assert(options.counter.len > 0);

    if (options.minimum == 0) return true;

    if (next_significant_front(
        tokens,
        .{ .limit = options.index, .start = options.open + 1 },
    )) |first| {
        if (counter_bound(
            context,
            .{ .limit = options.index, .position = first },
            options.counter,
        )) |head| {
            if (guards_the_loop(context, head, options.index, options.minimum)) return true;
        }
    }

    for (options.open + 1..options.index) |position| {
        const bound = counter_bound(
            context,
            .{ .limit = options.index, .position = @intCast(position) },
            options.counter,
        ) orelse continue;
        if (bound.guard) continue;
        if (bound.proven < options.minimum) continue;

        const brace = next_significant_front(
            tokens,
            .{ .limit = options.index, .start = bound.after },
        ) orelse continue;
        if (!std.mem.eql(u8, context.code_text(brace), "{")) continue;

        const open = context.lexer_index_from(tokens[brace].offset);
        const close = context.pairs.partner_of(open) orelse continue;

        if (context.tokens[close].offset > tokens[options.index].offset) return true;
    }

    return counter_and_proven(context, options);
}

fn counter_and_proven(context: *const Context, options: *const CounterQuery) bool {
    const tokens = context.code_tokens;

    assert(options.open < options.index);
    assert(options.index < tokens.len);
    assert(options.minimum > 0);

    var operands: AndOperands = .before(context, .{
        .offset = tokens[options.index].offset,
        .start = tokens[options.open].offset,
    });

    for (0..and_scan_max) |_| {
        const operand = operands.next(context) orelse return false;
        const bound = operand_bound(context, operand, options.counter) orelse continue;
        if (bound.guard) continue;
        if (bound.proven >= options.minimum) return true;
    }

    return false;
}

fn operand_bound(
    context: *const Context,
    operand: []const scylla.Token,
    counter: []const u8,
) ?CounterBound {
    assert(operand.len <= context.tokens.len);
    assert(counter.len > 0);

    const tokens = peel_outer_parens(context, operand);
    if (tokens.len < 3) return null;
    if (top_level_word(context, tokens, "or") != null) return null;

    const start = tokens.len - 3;

    if (start > 0) {
        if (!std.mem.eql(u8, context.text(tokens[start - 1]), "and")) return null;
    }

    return comparison_bound(
        &.{
            .left = context.text(tokens[start]),
            .operator = context.text(tokens[start + 1]),
            .right = context.text(tokens[start + 2]),
        },
        counter,
        context.lexer_index_from(tokens[start + 2].end()),
    );
}

fn counter_bound(
    context: *const Context,
    options: struct { limit: u32, position: u32 },
    counter: []const u8,
) ?CounterBound {
    const tokens = context.code_tokens;

    assert(options.position < options.limit);
    assert(options.limit <= tokens.len);
    assert(counter.len > 0);

    const open_after = spelled_significant_at(
        context,
        .{ .limit = options.limit, .start = options.position },
        &.{ "if", "(" },
    ) orelse return null;
    const left = next_significant_front(
        tokens,
        .{ .limit = options.limit, .start = open_after },
    ) orelse return null;
    const op_index = next_significant_front(
        tokens,
        .{ .limit = options.limit, .start = left + 1 },
    ) orelse return null;
    const right = next_significant_front(
        tokens,
        .{ .limit = options.limit, .start = op_index + 1 },
    ) orelse return null;
    const close = next_significant_front(
        tokens,
        .{ .limit = options.limit, .start = right + 1 },
    ) orelse return null;
    if (!std.mem.eql(u8, context.code_text(close), ")")) return null;

    return comparison_bound(
        &.{
            .left = context.code_text(left),
            .operator = context.code_text(op_index),
            .right = context.code_text(right),
        },
        counter,
        close + 1,
    );
}

fn comparison_bound(
    comparison: *const struct { left: []const u8, operator: []const u8, right: []const u8 },
    counter: []const u8,
    after: u32,
) ?CounterBound {
    assert(counter.len > 0);
    assert(after > 0);

    if (!scan.word_in(&comparison_words, comparison.operator)) return null;

    const left_matches = std.mem.eql(u8, comparison.left, counter);
    const right_matches = std.mem.eql(u8, comparison.right, counter);
    var value: u64 = 0;
    var flipped = false;

    if (left_matches) {
        value = decimal_of(comparison.right) orelse return null;
    } else if (right_matches) {
        value = decimal_of(comparison.left) orelse return null;
        flipped = true;
    } else {
        return null;
    }

    return counter_bound_from_operator(comparison.operator, value, flipped, after);
}

fn counter_bound_from_operator(
    operator: []const u8,
    value: u64,
    flipped: bool,
    after: u32,
) ?CounterBound {
    assert(operator.len > 0);
    assert(value < std.math.maxInt(u64));
    assert(after > 0);

    if (std.mem.eql(u8, operator, "==")) {
        if (value != 0) return null;

        return .{ .after = after, .guard = true, .proven = 1 };
    }

    if (std.mem.eql(u8, operator, "!=")) {
        if (value != 0) return null;

        return .{ .after = after, .guard = false, .proven = 1 };
    }

    const less_than = if (flipped)
        std.mem.eql(u8, operator, ">")
    else
        std.mem.eql(u8, operator, "<");
    const at_most = if (flipped)
        std.mem.eql(u8, operator, ">=")
    else
        std.mem.eql(u8, operator, "<=");
    const greater_than = if (flipped)
        std.mem.eql(u8, operator, "<")
    else
        std.mem.eql(u8, operator, ">");
    const at_least = if (flipped)
        std.mem.eql(u8, operator, "<=")
    else
        std.mem.eql(u8, operator, ">=");

    if (less_than) return .{ .after = after, .guard = true, .proven = value };
    if (at_most) return .{ .after = after, .guard = true, .proven = value + 1 };
    if (greater_than) return .{ .after = after, .guard = false, .proven = value + 1 };
    if (at_least) return .{ .after = after, .guard = false, .proven = value };
    return null;
}

fn guards_the_loop(
    context: *const Context,
    bound: CounterBound,
    limit: u32,
    minimum: u64,
) bool {
    const tokens = context.code_tokens;

    assert(bound.after <= limit);
    assert(limit <= tokens.len);
    assert(minimum > 0);

    if (!bound.guard) return false;
    if (bound.proven < minimum) return false;

    const first = next_significant_front(tokens, .{ .limit = limit, .start = bound.after }) orelse
        return false;

    if (std.mem.eql(u8, context.code_text(first), "{")) {
        return spelled_significant_at(
            context,
            .{ .limit = limit, .start = first },
            &.{ "{", "continue", ";", "}" },
        ) != null;
    }

    return spelled_significant_at(
        context,
        .{ .limit = limit, .start = first },
        &.{ "continue", ";" },
    ) != null;
}

fn spelled_significant_at(
    context: *const Context,
    options: struct { limit: u32, start: u32 },
    words: []const []const u8,
) ?u32 {
    const tokens = context.code_tokens;

    assert(options.start <= options.limit);
    assert(options.limit <= tokens.len);
    assert(words.len > 0);

    var cursor = options.start;

    for (words) |word| {
        const at = next_significant_front(
            tokens,
            .{ .limit = options.limit, .start = cursor },
        ) orelse return null;

        if (!std.mem.eql(u8, context.code_text(at), word)) return null;

        cursor = at + 1;
    }

    assert(cursor <= options.limit);

    return cursor;
}

fn next_significant_front(
    tokens: []const scylla.Token,
    options: struct { limit: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.limit);
    assert(options.limit <= tokens.len);

    for (tokens[options.start..options.limit], options.start..) |token, index| {
        if (scylla.Token.is_significant(token.kind)) return @intCast(index);
    }

    return null;
}

fn spelled_at(context: *const Context, position: u32, words: []const []const u8) bool {
    const tokens = context.code_tokens;

    assert(position < tokens.len);
    assert(words.len > 0);

    if (position + words.len > tokens.len) return false;

    for (words, position..) |word, at| {
        if (!std.mem.eql(u8, context.code_text(@intCast(at)), word)) return false;
    }

    return true;
}

pub fn slice_index_proven(context: *const Context, body: View, path: FieldPath) ?SliceUse {
    assert(path.last < context.code_tokens.len);
    assert(body.span().end() <= context.source.len);

    if (slice_subtract_amount(context, path.last)) |amount| {
        if (slice_length_proven(context, body, path, amount)) return .handled;
    }

    if (slice_variable_index_proven(context, body, path)) |proven| return proven;

    const access = slice_access(context, path) orelse return null;
    if (!slice_length_proven(context, body, path, access.bound)) return null;
    if (access.element_end) |end| return .{ .element = end };
    return .handled;
}

fn slice_subtract_amount(context: *const Context, index: u32) ?u64 {
    const tokens = context.code_tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    if (index + 4 >= tokens.len) return null;
    if (!field_dot(tokens[index + 1])) return null;
    if (!std.mem.eql(u8, context.code_text(index + 2), "len")) return null;
    if (!std.mem.eql(u8, context.code_text(index + 3), "-")) return null;

    const amount = decimal_of(context.code_text(index + 4)) orelse return null;

    return if (amount > 0) amount else null;
}

fn slice_length_proven(context: *const Context, body: View, path: FieldPath, bound: u64) bool {
    const tokens = context.code_tokens;

    assert(path.last < tokens.len);
    assert(body.span().end() <= context.source.len);

    if (bound == 0) return true;

    const name = path_text(context, path);
    const target_offset = tokens[path.first].offset;
    const place: domain_lookups.Place = .{ .body = body, .offset = target_offset };
    if (domain_lookups.length_min(context, name, place) >= bound) return true;

    var branches = branches_around(context, body, target_offset);

    for (0..branches.remaining) |_| {
        const statement = branches.next() orelse break;
        const condition = branch_condition(context, statement) orelse continue;
        const proof = slice_length_condition(
            context,
            statement,
            &.{ .condition = condition, .name = name },
        ) orelse continue;
        if (proof.length < bound) continue;
        if (proof.negated) continue;
        if (!statement.zig.holds(.else_keyword)) return true;
    }

    return false;
}

pub fn branch_leaves(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    const lead = branch_no_else_lead_word(context, statement) orelse return false;

    return scan.word_in(&.{ "break", "continue", "return" }, lead);
}

fn slice_access(context: *const Context, path: FieldPath) ?SliceAccess {
    const tokens = context.code_tokens;

    assert(path.first <= path.last);
    assert(path.last < tokens.len);

    const last = path.last;

    assert(tokens[last].end() <= context.source.len);

    if (last + 3 >= tokens.len) return null;
    if (!std.mem.eql(u8, context.code_text(last + 1), "[")) return null;
    if (slice_tail_access(context, path)) |access| return access;

    const start = decimal_of(context.code_text(last + 2)) orelse return null;
    const next = context.code_text(last + 3);
    if (std.mem.eql(u8, next, "]")) return .{ .bound = start + 1, .element_end = last + 3 };
    if (!std.mem.eql(u8, next, "..")) return null;
    if (last + 4 >= tokens.len) return null;

    if (std.mem.eql(u8, context.code_text(last + 4), "]")) {
        return .{ .bound = start, .element_end = null };
    }

    if (start == 0) {
        if (slice_prefix_tail_access(context, path)) |access| return access;
    }

    const end_value = decimal_of(context.code_text(last + 4)) orelse return null;
    if (end_value < start) return null;
    if (last + 5 >= tokens.len) return null;
    if (!std.mem.eql(u8, context.code_text(last + 5), "]")) return null;
    return .{ .bound = end_value, .element_end = null };
}

fn slice_tail_access(context: *const Context, path: FieldPath) ?SliceAccess {
    const tokens = context.code_tokens;

    assert(path.first <= path.last);
    assert(path.last < tokens.len);

    const named = path_spelled_at(context, path.last + 2, path) orelse return null;
    const amount = slice_subtract_amount(context, named) orelse return null;
    const close = named + 5;
    if (close >= tokens.len) return null;

    if (std.mem.eql(u8, context.code_text(close), "]")) {
        return .{ .bound = amount, .element_end = close };
    }

    if (close + 1 >= tokens.len) return null;
    if (!std.mem.eql(u8, context.code_text(close), "..")) return null;
    if (!std.mem.eql(u8, context.code_text(close + 1), "]")) return null;
    return .{ .bound = amount, .element_end = null };
}

fn slice_prefix_tail_access(context: *const Context, path: FieldPath) ?SliceAccess {
    const tokens = context.code_tokens;

    assert(path.first <= path.last);
    assert(path.last < tokens.len);

    const named = path_spelled_at(context, path.last + 4, path) orelse return null;
    const amount = slice_subtract_amount(context, named) orelse return null;
    const close = named + 5;
    if (close >= tokens.len) return null;
    if (!std.mem.eql(u8, context.code_text(close), "]")) return null;
    return .{ .bound = amount, .element_end = null };
}

pub fn slice_length_condition(
    context: *const Context,
    statement: View,
    options: *const struct { condition: []const u8, name: []const u8 },
) ?LengthProof {
    assert(statement.span().end() <= context.source.len);
    assert(options.condition.len <= std.math.maxInt(u32));
    assert(options.name.len > 0);

    if (prefix_length(
        context,
        statement,
        &.{ .condition = options.condition, .name = options.name },
    )) |length| {
        return .{ .length = length, .negated = std.mem.startsWith(u8, options.condition, "!") };
    }

    for (operators_on_length) |operator| {
        const at = std.mem.find(u8, options.condition, operator) orelse continue;
        const left = without_edge_comments(options.condition[0..at]);
        const right = without_edge_comments(options.condition[at + operator.len ..]);

        if (is_length_of(&.{ .name = options.name, .side = left })) {
            const value = decimal_of(right) orelse return null;

            return slice_length_from_operator(operator, value, false);
        }

        if (is_length_of(&.{ .name = options.name, .side = right })) {
            const value = decimal_of(left) orelse return null;

            return slice_length_from_operator(operator, value, true);
        }
    }

    return null;
}

fn prefixed_name(condition: []const u8) ?[]const u8 {
    assert(condition.len <= std.math.maxInt(u32));

    const start = std.mem.find(u8, condition, "(u8, ") orelse return null;
    const rest = condition[start + "(u8, ".len ..];
    const close = std.mem.findScalarLast(u8, rest, '"') orelse return null;
    const open = std.mem.findScalarLast(u8, rest[0..close], '"') orelse return null;

    return std.mem.cutSuffix(u8, rest[0..open], ", ");
}

fn is_length_of(options: *const struct { name: []const u8, side: []const u8 }) bool {
    assert(options.name.len > 0);
    assert(options.side.len <= std.math.maxInt(u32));

    const rest = std.mem.cutPrefix(u8, options.side, options.name) orelse return false;

    return std.mem.eql(u8, rest, ".len");
}

fn slice_length_from_operator(operator: []const u8, value: u64, flipped: bool) ?LengthProof {
    assert(operator.len > 0);
    assert(value < std.math.maxInt(u64));

    if (std.mem.eql(u8, operator, "==")) {
        return if (value == 0) .{ .length = 1, .negated = true } else null;
    }

    if (std.mem.eql(u8, operator, "!=")) {
        return if (value == 0) .{ .length = 1, .negated = false } else null;
    }

    const less_than = if (flipped)
        std.mem.eql(u8, operator, ">")
    else
        std.mem.eql(u8, operator, "<");
    const at_most = if (flipped)
        std.mem.eql(u8, operator, ">=")
    else
        std.mem.eql(u8, operator, "<=");
    const at_least = if (flipped)
        std.mem.eql(u8, operator, "<=")
    else
        std.mem.eql(u8, operator, ">=");
    const greater_than = if (flipped)
        std.mem.eql(u8, operator, "<")
    else
        std.mem.eql(u8, operator, ">");

    if (less_than) return if (value > 0) .{ .length = value, .negated = true } else null;
    if (at_most) return .{ .length = value + 1, .negated = true };
    if (at_least) return .{ .length = value, .negated = false };
    if (greater_than) return .{ .length = value + 1, .negated = false };
    return null;
}

pub fn branch_condition(context: *const Context, statement: View) ?[]const u8 {
    assert(statement.span().end() <= context.source.len);

    if (statement.category() != .branch) return null;

    const parens = branch_condition_parens(context, statement) orelse return null;
    const open_end = context.tokens[parens.open].end();
    const close_offset = context.tokens[parens.close].offset;
    const condition = context.source[open_end..close_offset];

    return scan.trim_ascii(condition);
}

fn prefix_length(
    context: *const Context,
    statement: View,
    options: *const struct { condition: []const u8, name: []const u8 },
) ?u64 {
    assert(statement.span().end() <= context.source.len);
    assert(options.condition.len <= std.math.maxInt(u32));
    assert(options.name.len > 0);

    const plain = scan.trim_ascii(
        std.mem.cutPrefix(u8, options.condition, "!") orelse options.condition,
    );
    const open = std.mem.findScalar(u8, plain, '(') orelse return null;
    const callee = scan.trim_ascii(plain[0..open]);
    if (callee.len == 0) return null;
    if (!remote_domains.std_starts_with_local(context, statement, callee)) return null;

    const rest = std.mem.cutPrefix(u8, plain[open + 1 ..], "u8, ") orelse return null;
    const after = std.mem.cutPrefix(u8, rest, options.name) orelse return null;
    const quoted = std.mem.cutPrefix(u8, after, ", \"") orelse return null;
    const close = std.mem.findScalar(u8, quoted, '"') orelse return null;
    const tail = scan.trim_ascii(quoted[close + 1 ..]);

    if (!std.mem.eql(u8, tail, ")")) return null;
    if (std.mem.findScalar(u8, quoted[0..close], '\\') != null) return null;
    return close;
}

fn parameter_type_of(context: *const Context, function: Function, name: []const u8) []const u8 {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return "";
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const span = parameter.type_span orelse return "";

        return scan.trim_ascii(context.span_text(span));
    }

    return "";
}

pub fn is_assertion_call(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);
    assert(node.index() < context.front.node_count());

    if (node.as_call()) |call| {
        if (callee_written(context, call)) |written| {
            if (remote_domains.is_assert_or_expect_local(context, call, written)) return true;
        }
    }

    return context.is_assertion(node);
}

pub fn std_assert_helper_name(context: *const Context, statement: View) ?[]const u8 {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (context.front.language != .zig) return null;

    const call = statement.as_call() orelse call: {
        const child = statement.child_first_of(.call) orelse return null;

        break :call child.as_call() orelse return null;
    };

    const written = callee_written(context, call) orelse return null;

    return remote_domains.std_assert_helper_name_local(context, call, written);
}

fn callee_written(context: *const Context, call: scylla.View.Call) ?[]const u8 {
    assert(call.view.span().end() <= context.source.len);

    if (call.callee()) |callee| return callee.text(context.source);

    const token = call.name_token() orelse return null;

    return context.front_text(token);
}

fn integer_type(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    return remote_domains.integer_type(text);
}

fn inside_brackets(context: *const Context, body: View, offset: u32) bool {
    assert(body.span().end() <= context.source.len);
    assert(offset < context.source.len);

    var enclosing = context.pairs.enclosing_at(offset);

    for (0..64) |_| {
        const group = enclosing orelse return false;
        const open = context.tokens[group.open];
        if (open.offset < body.span().offset) return false;
        if (open.is_punctuation(.bracket_open)) return true;

        enclosing = context.pairs.enclosing_at(open.offset);
    }

    return false;
}

fn field_dot(token: scylla.Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (!token.is_punctuation(.dot)) return false;

    assert(token.length > 0);

    return token.length == 1;
}

fn path_end(tokens: []const scylla.Token, index: usize) usize {
    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    var last = index;

    for (0..field_depth_max) |_| {
        if (last + 2 >= tokens.len) break;
        if (!field_dot(tokens[last + 1])) break;
        if (tokens[last + 2].kind != .identifier) break;

        if (last + 3 < tokens.len) {
            if (tokens[last + 3].is_punctuation(.paren_open)) break;
        }

        last += 2;
    }

    assert(last < tokens.len);

    return last;
}

fn direct_assertion(context: *const Context, statement: View) bool {
    if (is_comptime_assertion(context, statement)) return true;
    if (statement.category() != .call) return false;
    return is_assertion_call(context, statement);
}

pub fn is_comptime_assertion(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const text = scan.trim_ascii(statement.text(context.source));
    const rest = std.mem.cutPrefix(u8, text, "comptime") orelse return false;
    if (rest.len == 0) return false;
    if (scan.is_identifier_part(rest[0])) return false;

    var current = statement;

    for (0..wrapper_depth_max) |_| {
        var children = current.children();
        const child = children.next() orelse return false;
        if (children.next() != null) return false;
        if (child.category() == .call) return is_assertion_call(context, child);

        current = child;
    }

    return false;
}

fn has_late_contract(
    domains: *const Domains,
    context: *const Context,
    function: Function,
    name: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const body = function.body() orelse return false;
    var children = body.children();
    var written: Names = .{ .values = undefined, .count = 0 };
    var written_collected: u32 = 0;
    var used = false;

    for (0..children.remaining) |position| {
        const statement = children.next() orelse break;
        if (!span_mentions(context, statement.span(), name)) continue;

        if (direct_assertion(context, statement)) {
            const limit: u32 = @intCast(position + 1);

            written_collect(context, function, body, &written, &written_collected, limit);

            if (written.mentions(context, statement.span())) continue;

            if (used) {
                if (domains.mutated_before(context, function, statement)) continue;
            }

            return used;
        }

        if (guards_name(context, statement, name)) {
            const limit: u32 = @intCast(position + 1);

            written_collect(context, function, body, &written, &written_collected, limit);

            if (written.mentions(context, statement.span())) continue;
            return used;
        }

        if (exits_early(context, statement)) continue;

        used = true;
    }

    return false;
}

fn written_collect(
    context: *const Context,
    function: Function,
    body: View,
    written: *Names,
    collected: *u32,
    limit: u32,
) void {
    assert(function.view.span().end() <= context.source.len);
    assert(body.span().end() <= context.source.len);
    assert(collected.* <= limit);

    var children = body.children();

    for (0..limit) |index| {
        const statement = children.next() orelse break;
        if (index < collected.*) continue;

        written_push(context, written, statement);
        addressed_push(context, function, written, statement);
        computed_push(context, written, statement);
    }

    collected.* = limit;
}

fn written_push(context: *const Context, written: *Names, statement: View) void {
    assert(written.count <= written.values.len);
    assert(statement.span().end() <= context.source.len);

    if (statement.category() != .assignment) return;
    if (written.count == written.values.len) return;

    var children = statement.children();
    const target = children.next() orelse return;
    const text = scan.trim_ascii(target.text(context.source));
    if (text.len == 0) return;

    written.values[written.count] = text;
    written.count += 1;
}

fn addressed_push(
    context: *const Context,
    function: Function,
    written: *Names,
    statement: View,
) void {
    assert(function.view.span().end() <= context.source.len);
    assert(written.count <= written.values.len);
    assert(statement.span().end() <= context.source.len);

    const tokens = context.tokens_in(statement.span());

    for (tokens, 0..) |token, index| {
        if (written.count == written.values.len) return;
        if (index < 2) continue;
        if (token.kind != .identifier) continue;

        const before = context.text(tokens[index - 1]);
        const addressed = std.mem.eql(u8, before, "&");
        const opening = if (addressed) context.text(tokens[index - 2]) else before;
        if (!scan.word_in(&.{ "(", "," }, opening)) continue;

        const last = path_end(tokens, index);
        const text = context.source[token.offset..tokens[last].end()];

        if (!addressed) {
            if (last != index) continue;
            if (!mutable_pointer(parameter_type_of(context, function, text))) continue;
        }

        written.values[written.count] = text;
        written.count += 1;
    }
}

fn mutable_pointer(typed: []const u8) bool {
    if (!std.mem.startsWith(u8, typed, "*")) return false;
    return !std.mem.startsWith(u8, scan.trim_ascii(typed[1..]), "const");
}

fn computed_push(context: *const Context, written: *Names, statement: View) void {
    assert(written.count <= written.values.len);
    assert(statement.span().end() <= context.source.len);

    if (written.count == written.values.len) return;
    if (statement.category() != .declaration) return;

    const declaration = statement.as_declaration() orelse return;
    const position = declaration.name_token() orelse return;
    const value = declaration.value() orelse return;
    if (remote_domains.copies_a_name(value.text(context.source))) return;

    written.values[written.count] = context.front_text(position);
    written.count += 1;
}

pub fn branch_condition_parens(context: *const Context, statement: View) ?ParenSpan {
    assert(statement.span().end() <= context.source.len);
    assert(statement.category() == .branch);

    if (statement.is_an_arm()) return null;

    const tokens = context.tokens_in(statement.span());
    if (tokens.len < 4) return null;

    const first = next_significant_in(tokens, 0) orelse return null;
    if (!std.mem.eql(u8, context.text(tokens[first]), "if")) return null;

    const open_position = next_significant_in(tokens, first + 1) orelse return null;
    if (!tokens[open_position].is_punctuation(.paren_open)) return null;

    const open = context.lexer_index_from(tokens[open_position].offset);
    const close = context.pairs.partner_of(open) orelse return null;

    assert(close > open);
    assert(close < context.tokens.len);

    return .{ .close = close, .open = open };
}

fn next_significant_token(
    context: *const Context,
    options: struct { end_offset: u32, start: u32 },
) ?u32 {
    assert(options.start <= context.tokens.len);
    assert(options.end_offset <= context.source.len);

    for (context.tokens[options.start..], options.start..) |token, index| {
        if (token.offset >= options.end_offset) break;
        if (scylla.Token.is_significant(token.kind)) return @intCast(index);
    }

    return null;
}

fn significant_before_in(tokens: []const scylla.Token, index: usize) ?usize {
    assert(index <= tokens.len);

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        if (scylla.Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < index);

            return cursor;
        }
    }

    return null;
}

fn next_significant_in(tokens: []const scylla.Token, start: usize) ?usize {
    assert(start <= tokens.len);

    for (tokens[start..], start..) |token, index| {
        if (scylla.Token.is_significant(token.kind)) return index;
    }

    return null;
}

fn branch_no_else_lead_word(context: *const Context, statement: View) ?[]const u8 {
    assert(statement.span().end() <= context.source.len);

    if (statement.category() != .branch) return null;

    if (statement == .zig) {
        if (statement.zig.holds(.else_keyword)) return null;
    }

    const parens = branch_condition_parens(context, statement) orelse return null;
    const end = statement.span().end();
    var index = next_significant_token(
        context,
        .{ .end_offset = end, .start = parens.close + 1 },
    ) orelse return null;

    if (std.mem.eql(u8, context.text(context.tokens[index]), "{")) {
        index = next_significant_token(
            context,
            .{ .end_offset = end, .start = index + 1 },
        ) orelse return null;
    }

    return context.text(context.tokens[index]);
}

fn exits_early(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const lead = branch_no_else_lead_word(context, statement) orelse return false;

    return std.mem.eql(u8, lead, "return");
}

fn mutated_before(
    domains: *const Domains,
    context: *const Context,
    function: Function,
    contract: View,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(contract.span().end() <= context.source.len);

    const body = function.body() orelse return false;
    var calls = body_views(context, .call, body);

    for (0..calls.remaining) |_| {
        const node = calls.next() orelse break;
        if (node.span().offset >= contract.span().offset) break;

        const owner = context.function_at(node.span().offset) orelse continue;
        if (owner.index() != function.view.index()) continue;

        const call = node.as_call() orelse continue;
        const callee = callee_written(context, call) orelse continue;
        const dot = std.mem.findScalarLast(u8, callee, '.') orelse continue;
        if (dot == 0) continue;
        if (!span_mentions_path(context, contract.span(), callee[0..dot])) continue;
        if (remote_domains.mutates_cached(context, domains.remote, function, callee)) return true;
    }

    return false;
}

pub fn is_guard(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    return guard_of(context, statement) != null;
}

fn guard_of(context: *const Context, statement: View) ?Guard {
    assert(statement.span().end() <= context.source.len);

    if (context.front.language == .python) {
        return if (is_raise_guard(context, statement)) .fails else null;
    }

    if (context.front.language == .zig) {
        if (statement.category() != .branch) return null;

        if (statement == .zig) {
            if (statement.zig.holds(.else_keyword)) return null;
        }

        if (branch_condition_parens(context, statement)) |parens| {
            if (fails_compilation(context, statement, parens.close)) return .fails;
            if (zig_guard_body(context, statement, parens.close)) |found| return found;
        }

        return if (support.is_panic_guard(context, statement)) .fails else null;
    }

    return if (support.is_panic_guard(context, statement)) .fails else null;
}

fn zig_guard_body(context: *const Context, statement: View, close: u32) ?Guard {
    assert(statement.span().end() <= context.source.len);
    assert(close < context.tokens.len);

    const end = statement.span().end();
    const first = next_significant_token(
        context,
        .{ .end_offset = end, .start = close + 1 },
    ) orelse return null;
    var range_start = first;
    var range_end_offset = end;

    if (std.mem.eql(u8, context.text(context.tokens[first]), "{")) {
        const brace_close = context.pairs.partner_of(first) orelse return null;
        if (context.tokens[brace_close].end() > end) return null;
        if (next_significant_token(
            context,
            .{ .end_offset = end, .start = brace_close + 1 },
        ) != null) return null;

        range_start = first + 1;
        range_end_offset = context.tokens[brace_close].offset;
    }

    var words: [6]scylla.Token = undefined;
    var count: usize = 0;

    for (context.tokens[range_start..]) |token| {
        if (token.offset >= range_end_offset) break;
        if (!scylla.Token.is_significant(token.kind)) continue;
        if (count == words.len) return null;

        words[count] = token;
        count += 1;
    }

    if (count > 0) {
        if (words[count - 1].is_punctuation(.semicolon)) count -= 1;
    }

    return zig_guard_tokens(context, statement, words[0..count]);
}

fn zig_guard_tokens(
    context: *const Context,
    statement: View,
    words: []const scylla.Token,
) ?Guard {
    assert(statement.span().end() <= context.source.len);
    assert(words.len <= 6);

    if (words.len == 1) {
        return if (std.mem.eql(u8, context.text(words[0]), "unreachable")) .fails else null;
    }

    if (words.len == 2) {
        if (!std.mem.eql(u8, context.text(words[0]), "return")) return null;

        const target = context.text(words[1]);

        if (scan.word_in(&.{ "false", "null", "true" }, target)) return .returns;
        return null;
    }

    if (words.len != 4) return null;
    if (!std.mem.eql(u8, context.text(words[0]), "return")) return null;
    if (!field_dot(words[2])) return null;

    const set = context.text(words[1]);
    const member = context.text(words[3]);

    if (std.mem.eql(u8, set, "error")) {
        return if (words[3].kind == .identifier) .returns else null;
    }

    if (returns_a_named_error(context, statement, &.{ .name = member, .set = set })) {
        return .returns;
    }
    return null;
}

pub fn guard_condition(context: *const Context, statement: View) ?[]const u8 {
    if (!is_guard(context, statement)) return null;
    if (context.front.language == .python) return raise_guard_condition(context, statement);

    if (context.front.language == .zig) {
        if (branch_condition_parens(context, statement)) |parens| {
            assert(parens.close > parens.open);
            assert(context.tokens[parens.close].offset <= context.source.len);

            const open_end = context.tokens[parens.open].end();

            return context.source[open_end..context.tokens[parens.close].offset];
        }
    }

    const span = support.panic_guard_condition_span(context, statement) orelse return null;

    return context.span_text(span);
}

fn is_raise_guard(context: *const Context, statement: View) bool {
    assert(context.front.language == .python);
    assert(statement.span().end() <= context.source.len);

    return raise_guard_innermost(context, statement) != null;
}

fn raise_guard_innermost(context: *const Context, statement: View) ?View {
    assert(context.front.language == .python);
    assert(statement.span().end() <= context.source.len);

    var current = statement;

    for (0..raise_guard_depth_max) |_| {
        if (current.category() != .branch) return null;

        const tokens = context.tokens_in(current.span());
        if (tokens.len == 0) return null;
        if (!tokens[0].is_keyword(.branch)) return null;

        var blocks = current.children_of(.block);
        if (blocks.count() != 1) return null;

        const body = blocks.next() orelse return null;
        var statements = body.children();
        const count = statements.count();
        if (count == 0) return null;
        if (count > 2) return null;

        const first = statements.next() orelse return null;

        assert(body.category() == .block);
        assert(first.index() > body.index());

        if (count == 2) {
            const second = statements.next() orelse return null;
            if (!raises(context, second)) return null;
            if (!feeds_the_raise(context, .{ .binding = first, .raising = second })) return null;

            return current;
        }

        if (raises(context, first)) return current;

        current = first;
    }

    return null;
}

fn raises(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const tokens = context.tokens_in(statement.span());
    if (tokens.len == 0) return false;
    if (tokens[0].kind != .keyword) return false;
    return std.mem.eql(u8, context.text(tokens[0]), "raise");
}

fn feeds_the_raise(context: *const Context, options: struct { binding: View, raising: View }) bool {
    if (options.binding.category() != .declaration) return false;

    const declaration = options.binding.as_declaration() orelse return false;
    const name = declaration.name_token() orelse return false;
    const text = context.front_text(name);

    assert(text.len > 0);
    assert(options.raising.index() > options.binding.index());

    return scan.find_word(&.{ .haystack = options.raising.text(context.source), .name = text });
}

fn raise_guard_condition(context: *const Context, statement: View) ?[]const u8 {
    assert(statement.span().end() <= context.source.len);

    const tokens = context.tokens_in(statement.span());
    const innermost = raise_guard_innermost(context, statement) orelse return null;
    const body = innermost.child_first_of(.block) orelse return null;

    assert(tokens.len > 0);
    assert(tokens[0].is_keyword(.branch));

    const start = tokens[0].end();
    const finish = body.span().offset;
    if (start > finish) return null;

    const spelled = scan.trim_ascii(context.source[start..finish]);
    const condition = std.mem.trimEnd(u8, spelled, ":");

    return scan.trim_ascii(condition);
}

fn guards_name(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    return guard_checks_name(context, statement, name);
}

pub fn guard_checks_name(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    if (guard_of(context, statement) == null) return false;

    if (context.front.language == .python) {
        const span = raise_guard_condition_span(context, statement) orelse return false;

        return span_mentions(context, span, name);
    }

    if (context.front.language != .zig) {
        const span = support.panic_guard_condition_span(context, statement) orelse return false;

        return span_mentions(context, span, name);
    }

    const parens = branch_condition_parens(context, statement) orelse return false;
    if (parens.close <= parens.open + 1) return false;

    return condition_checks_name(context, .{ .end = parens.close, .start = parens.open + 1 }, name);
}

pub fn condition_checks_name(
    context: *const Context,
    bounds: struct { end: u32, start: u32 },
    name: []const u8,
) bool {
    assert(bounds.start < bounds.end);
    assert(bounds.end <= context.tokens.len);
    assert(name.len > 0);

    const condition = context.tokens[bounds.start..bounds.end];
    var matched: u32 = 0;

    for (condition, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (preceded_by_dot(condition, index)) continue;

        if (!guard_term_safe(context, condition, index)) return false;

        matched += 1;
    }

    return matched > 0;
}

fn guard_term_safe(context: *const Context, condition: []const scylla.Token, index: usize) bool {
    assert(index < condition.len);
    assert(condition[index].kind == .identifier);

    var first = index;
    var last = path_end(condition, index);

    for (0..4) |_| {
        const left = significant_before_in(condition, first) orelse break;
        const right = next_significant_in(condition, last + 1) orelse break;
        if (!std.mem.eql(u8, context.text(condition[left]), "(")) break;
        if (!std.mem.eql(u8, context.text(condition[right]), ")")) break;

        first = left;
        last = right;
    }

    const before = if (significant_before_in(condition, first)) |at|
        context.text(condition[at])
    else
        "";
    const after = if (next_significant_in(condition, last + 1)) |at|
        context.text(condition[at])
    else
        "";
    if (scan.word_in(&.{ "+", "-", "*", "/", "%" }, before)) return false;
    if (scan.word_in(&.{ "+", "-", "*" }, after)) return false;
    return true;
}

fn raise_guard_condition_span(context: *const Context, statement: View) ?scylla.Span {
    assert(statement.span().end() <= context.source.len);
    assert(context.front.language == .python);

    const tokens = context.tokens_in(statement.span());
    const innermost = raise_guard_innermost(context, statement) orelse return null;
    const body = innermost.child_first_of(.block) orelse return null;
    if (tokens.len == 0) return null;

    const start = tokens[0].end();
    const finish = body.span().offset;
    if (start >= finish) return null;

    return .{ .length = finish - start, .offset = start };
}

pub fn span_mentions(context: *const Context, span: scylla.Span, name: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    if (javascript.is_javascript(context)) return javascript.span_mentions(context, span, name);
    return span_mention_first(context, span, name) != null;
}

pub fn span_mention_first(
    context: *const Context,
    span: scylla.Span,
    name: []const u8,
) ?scylla.Span {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(span);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (preceded_by_dot(tokens, index)) continue;

        return token.span();
    }

    return null;
}

fn preceded_by_dot(tokens: []const scylla.Token, index: usize) bool {
    assert(index < tokens.len);

    var cursor = index;

    for (0..8) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        if (tokens[cursor].kind == .comment) continue;
        if (tokens[cursor].kind == .newline) continue;
        return field_dot(tokens[cursor]);
    }

    return false;
}

fn fails_compilation(context: *const Context, statement: View, close: u32) bool {
    assert(statement.span().end() <= context.source.len);
    assert(close < context.tokens.len);

    const end = statement.span().end();
    var index = next_significant_token(
        context,
        .{ .end_offset = end, .start = close + 1 },
    ) orelse return false;
    var body_end = end;

    if (std.mem.eql(u8, context.text(context.tokens[index]), "{")) {
        const brace_close = context.pairs.partner_of(index) orelse return false;
        if (context.tokens[brace_close].end() > end) return false;
        if (next_significant_token(
            context,
            .{ .end_offset = end, .start = brace_close + 1 },
        ) != null) return false;

        body_end = context.tokens[brace_close].offset;
        index = next_significant_token(
            context,
            .{ .end_offset = body_end, .start = index + 1 },
        ) orelse return false;
    }

    if (!std.mem.eql(u8, context.text(context.tokens[index]), "@compileError")) return false;

    const open_paren = next_significant_token(
        context,
        .{ .end_offset = body_end, .start = index + 1 },
    ) orelse return false;
    if (!context.tokens[open_paren].is_punctuation(.paren_open)) return false;

    const partner = context.pairs.partner_of(open_paren) orelse return false;

    assert(partner > open_paren);

    if (context.tokens[partner].end() > body_end) return false;

    var saw_semicolon = false;

    for (context.tokens[partner + 1 ..]) |token| {
        if (token.offset >= body_end) break;
        if (!scylla.Token.is_significant(token.kind)) continue;

        if (token.is_punctuation(.semicolon)) {
            if (saw_semicolon) return false;

            saw_semicolon = true;

            continue;
        }

        return false;
    }

    return true;
}

fn returns_a_named_error(
    context: *const Context,
    statement: View,
    options: *const struct { name: []const u8, set: []const u8 },
) bool {
    assert(statement.span().end() <= context.source.len);
    assert(options.set.len <= context.source.len);
    assert(options.name.len <= context.source.len);

    if (options.set.len == 0) return false;
    if (options.name.len == 0) return false;
    if (!is_identifier(options.set)) return false;
    if (!is_identifier(options.name)) return false;
    if (names_the_returned_error_set(context, statement, options.set)) return true;
    return declares_an_error_set(context, options.set);
}

fn names_the_returned_error_set(context: *const Context, statement: View, set: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(set.len > 0);

    const block = statement.parent() orelse return false;
    const owner = block.parent() orelse return false;
    const function = owner.as_function() orelse return false;
    const parameters = function.parameters_span() orelse return false;
    const body = function.body() orelse return false;

    if (body.index() != block.index()) return false;

    const start = parameters.end();
    const finish = body.span().offset;
    if (start > finish) return false;

    const signature = context.source[start..finish];
    const bang = std.mem.findScalar(u8, signature, '!') orelse return false;

    assert(bang < signature.len);

    return scan.find_word(&.{ .haystack = signature[0..bang], .name = set });
}

fn declares_an_error_set(context: *const Context, set: []const u8) bool {
    assert(set.len > 0);

    var declarations = context.nodes().nodes_of(&.{ .category = .declaration, .name = set });

    for (0..context.front.node_count()) |_| {
        const held = declarations.next() orelse break;
        const parent = held.parent() orelse continue;
        if (parent.category() != .file) continue;

        const public = strip_word(&.{ .text = held.text(context.source), .word = "pub" });
        const declared = strip_word(&.{ .text = public, .word = "const" });
        if (!std.mem.startsWith(u8, declared, set)) continue;

        const rest = std.mem.trimStart(u8, declared[set.len..], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, rest, "=")) continue;

        const value = std.mem.trimStart(u8, rest[1..], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, value, "error")) continue;

        const opening = std.mem.trimStart(u8, value["error".len..], scan.ascii_whitespace);
        if (std.mem.startsWith(u8, opening, "{")) return true;
    }

    return false;
}

fn strip_word(options: *const struct { text: []const u8, word: []const u8 }) []const u8 {
    assert(options.word.len > 0);

    const trimmed = scan.trim_ascii(options.text);

    if (!std.mem.startsWith(u8, trimmed, options.word)) return trimmed;
    if (trimmed.len == options.word.len) return trimmed;
    if (scan.is_identifier_part(trimmed[options.word.len])) return trimmed;
    return scan.trim_ascii(trimmed[options.word.len..]);
}

fn span_mentions_path(context: *const Context, span: scylla.Span, path: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(path.len > 0);

    if (is_identifier(path)) return span_mentions(context, span, path);

    const trimmed = scan.trim_ascii(path);
    if (trimmed.len == 0) return false;

    const tokens = context.tokens_in(span);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (preceded_by_dot(tokens, index)) continue;
        if (tokens_match_path(context, tokens[index..], trimmed)) return true;
    }

    return false;
}

fn tokens_match_path(
    context: *const Context,
    tokens: []const scylla.Token,
    path: []const u8,
) bool {
    assert(tokens.len > 0);
    assert(path.len > 0);

    var remaining = path;

    for (tokens) |token| {
        if (!scylla.Token.is_significant(token.kind)) continue;
        if (token.kind == .string) return false;

        const spelled = context.text(token);
        const rest = std.mem.cutPrefix(u8, remaining, spelled) orelse return false;

        if (token.kind == .identifier) {
            if (rest.len > 0) {
                if (scan.is_identifier_part(rest[0])) return false;
            }
        }

        remaining = std.mem.trimStart(u8, rest, scan.ascii_whitespace);
        if (remaining.len == 0) return true;
    }

    return false;
}

fn slice_variable_index_proven(context: *const Context, body: View, path: FieldPath) ?SliceUse {
    const tokens = context.code_tokens;

    assert(path.last < tokens.len);
    assert(body.span().end() <= context.source.len);

    if (context.front.language != .zig) return null;

    const access = parse_variable_access(context, path.last) orelse return null;

    if (!access.strict) {
        if (next_significant_front(
            tokens,
            .{ .limit = @intCast(tokens.len), .start = access.close + 1 },
        )) |after| {
            if (std.mem.eql(u8, context.code_text(after), "[")) return null;
        }
    }

    const first = context.lexer_index_from(tokens[path.first].offset);
    const last = context.lexer_index_from(tokens[path.last].offset);
    if (last >= context.tokens.len) return null;

    const query: IndexBoundQuery = .{
        .expression_offset = tokens[path.first].offset,
        .index_name = access.index_name,
        .slice_tokens = context.tokens[first .. last + 1],
        .strict = access.strict,
    };

    if (!index_bound_proven(context, body, &query)) return null;
    if (access.strict) return .{ .element = access.close };
    return .handled;
}

fn parse_variable_access(context: *const Context, index: u32) ?VariableAccess {
    const tokens = context.code_tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    const limit: u32 = @intCast(tokens.len);
    const open = next_significant_front(tokens, .{ .limit = limit, .start = index + 1 }) orelse
        return null;
    if (!std.mem.eql(u8, context.code_text(open), "[")) return null;

    const first = next_significant_front(tokens, .{ .limit = limit, .start = open + 1 }) orelse
        return null;
    const second = next_significant_front(tokens, .{ .limit = limit, .start = first + 1 }) orelse
        return null;
    const second_text = context.code_text(second);

    if (tokens[first].kind == .identifier) {
        if (std.mem.eql(u8, second_text, "]")) {
            return .{ .close = second, .index_name = context.code_text(first), .strict = true };
        }

        if (!std.mem.eql(u8, second_text, "..")) return null;

        const third = next_significant_front(
            tokens,
            .{ .limit = limit, .start = second + 1 },
        ) orelse return null;
        if (!std.mem.eql(u8, context.code_text(third), "]")) return null;

        return .{ .close = third, .index_name = context.code_text(first), .strict = false };
    }

    if (!std.mem.eql(u8, context.code_text(first), "0")) return null;
    if (!std.mem.eql(u8, second_text, "..")) return null;

    const third = next_significant_front(tokens, .{ .limit = limit, .start = second + 1 }) orelse
        return null;
    if (tokens[third].kind != .identifier) return null;

    const last = slice_length_end(context, tokens, third) orelse third;
    const fourth = next_significant_front(tokens, .{ .limit = limit, .start = last + 1 }) orelse
        return null;
    if (!std.mem.eql(u8, context.code_text(fourth), "]")) return null;

    return .{
        .close = fourth,
        .index_name = context.source[tokens[third].offset..tokens[last].end()],
        .strict = false,
    };
}

fn slice_length_end(context: *const Context, tokens: []const scylla.Token, index: u32) ?u32 {
    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    const limit: u32 = @intCast(tokens.len);
    const dot = next_significant_front(tokens, .{ .limit = limit, .start = index + 1 }) orelse
        return null;
    if (!field_dot(tokens[dot])) return null;

    const member = next_significant_front(tokens, .{ .limit = limit, .start = dot + 1 }) orelse
        return null;
    if (!std.mem.eql(u8, tokens[member].span().text(context.source), "len")) return null;

    return member;
}

pub fn bracket_index_proven(
    context: *const Context,
    body: View,
    tokens: []const scylla.Token,
    index: usize,
    typed: []const u8,
) bool {
    assert(index < tokens.len);
    assert(body.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;
    if (!unsigned_integer_type(typed)) return false;

    const token = tokens[index];
    const enclosing = context.pairs.enclosing_at(token.offset) orelse return false;
    const open = enclosing.open;
    if (!context.tokens[open].is_punctuation(.bracket_open)) return false;
    if (context.tokens[open].offset < body.span().offset) return false;
    if (inside_brackets(context, body, context.tokens[open].offset)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    const strict = bracket_access_strict(
        context,
        .{ .close = close, .open = open, .target_offset = token.offset },
    ) orelse return false;

    if (!strict) {
        if (next_significant_in(context.tokens, close + 1)) |after| {
            if (context.tokens[after].is_punctuation(.bracket_open)) return false;
        }
    }

    const slice_tokens = slice_path_before_bracket(context, body, open) orelse return false;
    const last = slice_length_end(context, context.tokens, @intCast(index)) orelse index;

    return index_bound_proven(context, body, &.{
        .expression_offset = slice_tokens[0].offset,
        .index_name = context.source[token.offset..context.tokens[last].end()],
        .slice_tokens = slice_tokens,
        .strict = strict,
    });
}

fn unsigned_integer_type(typed: []const u8) bool {
    assert(typed.len <= std.math.maxInt(u32));

    if (!integer_type(typed)) return false;
    if (std.mem.eql(u8, typed, "usize")) return true;
    if (scan.word_in(&.{ "c_uint", "c_ulong", "c_ulonglong", "c_ushort" }, typed)) return true;
    return typed.len >= 2 and typed[0] == 'u';
}

fn bracket_access_strict(
    context: *const Context,
    options: struct { close: u32, open: u32, target_offset: u32 },
) ?bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const inner = context.tokens[options.open + 1 .. options.close];
    var significant: [5]usize = undefined;
    var count: usize = 0;

    for (inner, 0..) |token, position| {
        if (!scylla.Token.is_significant(token.kind)) continue;
        if (count == significant.len) return null;

        significant[count] = position;
        count += 1;
    }

    if (count == 1) {
        return if (inner[significant[0]].offset == options.target_offset) true else null;
    }

    if (count == 2) {
        if (inner[significant[0]].offset != options.target_offset) return null;
        if (!std.mem.eql(u8, context.text(inner[significant[1]]), "..")) return null;
        return false;
    }

    if (count == 5) {
        if (!field_dot(inner[significant[3]])) return null;
        if (!std.mem.eql(u8, context.text(inner[significant[4]]), "len")) return null;

        count = 3;
    }

    if (count == 3) {
        if (!std.mem.eql(u8, context.text(inner[significant[0]]), "0")) return null;
        if (!std.mem.eql(u8, context.text(inner[significant[1]]), "..")) return null;
        if (inner[significant[2]].offset != options.target_offset) return null;
        return false;
    }

    return null;
}

fn slice_path_before_bracket(
    context: *const Context,
    body: View,
    open: u32,
) ?[]const scylla.Token {
    assert(open < context.tokens.len);
    assert(body.span().end() <= context.source.len);

    const end = significant_before_in(context.tokens, open) orelse return null;
    if (context.tokens[end].kind != .identifier) return null;
    if (context.tokens[end].offset < body.span().offset) return null;

    var start = end;

    for (0..field_depth_max) |_| {
        const dot = significant_before_in(context.tokens, start) orelse break;
        if (!field_dot(context.tokens[dot])) break;

        const previous = significant_before_in(context.tokens, dot) orelse return null;
        if (context.tokens[previous].kind != .identifier) return null;
        if (context.tokens[previous].offset < body.span().offset) return null;

        start = previous;
    }

    if (preceded_by_dot(context.tokens, start)) return null;

    return context.tokens[start .. end + 1];
}

fn index_bound_proven(context: *const Context, body: View, query: *const IndexBoundQuery) bool {
    assert(body.span().end() <= context.source.len);
    assert(query.index_name.len > 0);
    assert(query.slice_tokens.len > 0);

    if (and_guard_proves(context, body, query)) return true;
    if (body != .zig) return false;
    if (name_mutated_in(context, body.zig, query.index_name)) return false;

    if (query.slice_tokens.len == 1) {
        if (name_mutated_in(context, body.zig, context.text(query.slice_tokens[0]))) return false;
    }

    return branch_guard_proves(context, body, query);
}

fn branch_guard_proves(context: *const Context, body: View, query: *const IndexBoundQuery) bool {
    assert(body.span().end() <= context.source.len);
    assert(query.index_name.len > 0);

    const place: domain_lookups.Place = .{ .body = body, .offset = query.expression_offset };
    if (domain_lookups.bound_proof(context, query, place).satisfies(query.strict)) return true;

    var branches = branches_around(context, body, query.expression_offset);

    for (0..branches.remaining) |_| {
        const statement = branches.next() orelse break;
        if (statement.span().offset == query.expression_offset) continue;

        const parens = branch_condition_parens(context, statement) orelse continue;
        const cond = context.tokens[parens.open + 1 .. parens.close];
        if (enclosing_branch_proves(context, statement, cond, query)) return true;
    }

    return false;
}

fn enclosing_branch_proves(
    context: *const Context,
    statement: View,
    cond: []const scylla.Token,
    query: *const IndexBoundQuery,
) bool {
    assert(statement.span().contains(query.expression_offset));
    assert(cond.len <= context.tokens.len);

    const statement_view = statement.zig.as_statement() orelse return false;

    if (statement_view.body()) |then_body| {
        if (then_body.span().contains(query.expression_offset)) {
            if (condition_proves_when_true(context, cond, query).satisfies(query.strict)) {
                return true;
            }
        }
    }

    const else_body = statement_view.else_branch() orelse return false;
    if (!else_body.span().contains(query.expression_offset)) return false;
    return condition_proves_when_false(context, cond, query).satisfies(query.strict);
}

fn and_guard_proves(context: *const Context, body: View, query: *const IndexBoundQuery) bool {
    assert(body.span().end() <= context.source.len);
    assert(query.expression_offset >= body.span().offset);

    var operands: AndOperands = .before(context, .{
        .offset = query.expression_offset,
        .start = body.span().offset,
    });

    for (0..and_scan_max) |_| {
        const operand = operands.next(context) orelse return false;
        const proof = condition_proves_when_true(context, operand, query);
        if (proof.satisfies(query.strict)) return true;
    }

    return false;
}

fn and_steps_out_of_paren(context: *const Context, cursor: u32, text: []const u8) bool {
    assert(cursor < context.tokens.len);
    assert(text.len > 0);

    if (!std.mem.eql(u8, text, "(")) return false;

    if (significant_before_in(context.tokens, cursor)) |previous| {
        if (std.mem.eql(u8, context.text(context.tokens[previous]), "!")) return false;
    }

    return true;
}

fn and_lhs_start(
    context: *const Context,
    options: struct { and_index: u32, body_start: u32 },
) u32 {
    assert(options.body_start <= options.and_index);
    assert(options.and_index < context.tokens.len);

    var cursor = options.and_index;
    var depth: u32 = 0;

    for (0..and_scan_max) |_| {
        if (cursor <= options.body_start) return options.body_start;

        cursor -= 1;

        const token = context.tokens[cursor];
        if (!scylla.Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (scan.word_in(&.{ ")", "]", "}" }, text)) {
            depth += 1;

            continue;
        }

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            if (depth > 0) {
                depth -= 1;

                continue;
            }

            const result = cursor + 1;

            assert(result >= options.body_start);
            assert(result <= options.and_index);

            return result;
        }

        if (depth > 0) continue;

        if (scan.word_in(
            &.{ ";", ",", "=", "=>", "return", "or", "orelse", "catch", "|", "if", "while" },
            text,
        )) {
            const result = cursor + 1;

            assert(result >= options.body_start);
            assert(result <= options.and_index);

            return result;
        }
    }

    assert(cursor >= options.body_start);
    assert(cursor <= options.and_index);

    return cursor;
}

fn condition_proves_when_true(
    context: *const Context,
    raw_tokens: []const scylla.Token,
    query: *const IndexBoundQuery,
) BoundProof {
    assert(raw_tokens.len <= context.tokens.len);
    assert(query.index_name.len > 0);
    assert(query.slice_tokens.len > 0);

    var parts: Parts = .of(context, raw_tokens, &.{ .refused = "or", .word = "and" });
    var best: BoundProof = .none;

    for (0..raw_tokens.len + 1) |_| {
        const part = atom_proves_bound(context, parts.next() orelse break, query);

        best = BoundProof.stronger(.{ .first = best, .second = part.when_true });
    }

    return best;
}

fn condition_proves_when_false(
    context: *const Context,
    raw_tokens: []const scylla.Token,
    query: *const IndexBoundQuery,
) BoundProof {
    assert(raw_tokens.len <= context.tokens.len);
    assert(query.index_name.len > 0);
    assert(query.slice_tokens.len > 0);

    var parts: Parts = .of(context, raw_tokens, &.{ .refused = "and", .word = "or" });
    var best: BoundProof = .none;

    for (0..raw_tokens.len + 1) |_| {
        const part = atom_proves_bound(context, parts.next() orelse break, query);

        best = BoundProof.stronger(.{ .first = best, .second = part.when_false });
    }

    return best;
}

fn top_level_word(
    context: *const Context,
    tokens: []const scylla.Token,
    word: []const u8,
) ?usize {
    assert(word.len > 0);
    assert(tokens.len <= context.tokens.len);

    var depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        if (!scylla.Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            depth += 1;

            continue;
        }

        if (scan.word_in(&.{ ")", "]", "}" }, text)) {
            depth -|= 1;

            continue;
        }

        if (depth == 0) {
            if (std.mem.eql(u8, text, word)) return position;
        }
    }

    return null;
}

fn peel_outer_parens(
    context: *const Context,
    raw_tokens: []const scylla.Token,
) []const scylla.Token {
    assert(raw_tokens.len <= context.tokens.len);

    var tokens = trim_token_slice(raw_tokens);

    for (0..4) |_| {
        if (tokens.len < 2) break;
        if (!tokens[0].is_punctuation(.paren_open)) break;
        if (!tokens[tokens.len - 1].is_punctuation(.paren_close)) break;
        if (!token_parens_match_ends(tokens)) break;

        tokens = trim_token_slice(tokens[1 .. tokens.len - 1]);
    }

    return tokens;
}

fn trim_token_slice(tokens: []const scylla.Token) []const scylla.Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var start: usize = 0;
    var end: usize = tokens.len;

    for (tokens) |token| {
        if (scylla.Token.is_significant(token.kind)) break;

        start += 1;
    }

    for (0..end - start) |_| {
        if (scylla.Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    return tokens[start..end];
}

fn token_parens_match_ends(tokens: []const scylla.Token) bool {
    assert(tokens.len >= 2);
    assert(tokens[0].is_punctuation(.paren_open));

    var depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        if (token.is_punctuation(.paren_open)) depth += 1;

        if (token.is_punctuation(.paren_close)) {
            if (depth == 0) return false;

            depth -= 1;

            if (depth == 0) return position + 1 == tokens.len;
        }
    }

    return false;
}

fn atom_proves_bound(
    context: *const Context,
    raw_tokens: []const scylla.Token,
    query: *const IndexBoundQuery,
) BoundPair {
    assert(raw_tokens.len <= context.tokens.len);
    assert(query.index_name.len > 0);
    assert(query.slice_tokens.len > 0);

    const none: BoundPair = .{ .when_false = .none, .when_true = .none };
    const comparison = comparison_of(context, raw_tokens) orelse return none;

    if (side_is_index(context, comparison.left, query.index_name)) {
        if (side_is_slice_length(context, &.{
            .slice_tokens = query.slice_tokens,
            .tokens = comparison.right,
        })) return comparison.proves(.{ .flipped = false });
    }

    if (!side_is_slice_length(context, &.{
        .slice_tokens = query.slice_tokens,
        .tokens = comparison.left,
    })) return none;

    if (!side_is_index(context, comparison.right, query.index_name)) return none;
    return comparison.proves(.{ .flipped = true });
}

pub fn comparison_of(context: *const Context, raw_tokens: []const scylla.Token) ?Comparison {
    assert(raw_tokens.len <= context.tokens.len);
    assert(context.source.len > 0);

    var tokens = peel_outer_parens(context, raw_tokens);
    var negated = false;

    for (0..4) |_| {
        if (tokens.len < 2) break;
        if (!std.mem.eql(u8, context.text(tokens[0]), "!")) break;

        negated = !negated;
        tokens = peel_outer_parens(context, tokens[1..]);
    }

    const position = top_level_comparison(context, tokens) orelse return null;

    return .{
        .left = peel_outer_parens(context, tokens[0..position]),
        .negated = negated,
        .operator = context.text(tokens[position]),
        .right = peel_outer_parens(context, tokens[position + 1 ..]),
    };
}

fn top_level_comparison(context: *const Context, tokens: []const scylla.Token) ?usize {
    assert(tokens.len <= context.tokens.len);

    var depth: u32 = 0;
    var found: ?usize = null;

    for (tokens, 0..) |token, position| {
        if (!scylla.Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            depth += 1;

            continue;
        }

        if (scan.word_in(&.{ ")", "]", "}" }, text)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!scan.word_in(&comparison_words, text)) continue;
        if (found != null) return null;

        found = position;
    }

    return found;
}

fn bound_pair(operator: []const u8, options: struct { flipped: bool }) BoundPair {
    assert(operator.len > 0);
    assert(operator.len <= 2);

    const flipped = options.flipped;

    if (std.mem.eql(u8, operator, "==")) return .{ .when_false = .none, .when_true = .non_strict };
    if (std.mem.eql(u8, operator, "!=")) return .{ .when_false = .non_strict, .when_true = .none };

    const index_lt = if (flipped)
        std.mem.eql(u8, operator, ">")
    else
        std.mem.eql(u8, operator, "<");
    const index_le = if (flipped)
        std.mem.eql(u8, operator, ">=")
    else
        std.mem.eql(u8, operator, "<=");
    const index_ge = if (flipped)
        std.mem.eql(u8, operator, "<=")
    else
        std.mem.eql(u8, operator, ">=");
    const index_gt = if (flipped)
        std.mem.eql(u8, operator, "<")
    else
        std.mem.eql(u8, operator, ">");

    if (index_lt) return .{ .when_false = .none, .when_true = .strict };
    if (index_le) return .{ .when_false = .none, .when_true = .non_strict };
    if (index_ge) return .{ .when_false = .strict, .when_true = .none };
    if (index_gt) return .{ .when_false = .non_strict, .when_true = .none };
    return .{ .when_false = .none, .when_true = .none };
}

fn side_is_index(context: *const Context, tokens: []const scylla.Token, name: []const u8) bool {
    assert(name.len > 0);
    assert(tokens.len <= context.tokens.len);

    var remaining = name;

    for (tokens) |token| {
        if (!scylla.Token.is_significant(token.kind)) continue;

        remaining = std.mem.cutPrefix(u8, remaining, context.text(token)) orelse return false;
    }

    return remaining.len == 0;
}

fn side_is_slice_length(
    context: *const Context,
    options: *const struct { slice_tokens: []const scylla.Token, tokens: []const scylla.Token },
) bool {
    assert(options.slice_tokens.len > 0);
    assert(options.tokens.len <= context.tokens.len);

    var significant_index: usize = 0;

    for (options.slice_tokens) |slice_token| {
        if (!scylla.Token.is_significant(slice_token.kind)) continue;

        const next = next_significant_in(options.tokens, significant_index) orelse return false;
        if (!std.mem.eql(u8, context.text(options.tokens[next]), context.text(slice_token))) {
            return false;
        }

        significant_index = next + 1;
    }

    const dot = next_significant_in(options.tokens, significant_index) orelse return false;
    if (!field_dot(options.tokens[dot])) return false;

    const token_length = next_significant_in(options.tokens, dot + 1) orelse return false;
    if (options.tokens[token_length].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(options.tokens[token_length]), "len")) return false;
    return next_significant_in(options.tokens, token_length + 1) == null;
}

pub fn measured_by(
    context: *const Context,
    tokens: []const scylla.Token,
) ?[]const scylla.Token {
    assert(tokens.len <= context.tokens.len);

    const last = significant_before_in(tokens, tokens.len) orelse return null;
    if (tokens[last].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(tokens[last]), "len")) return null;

    const dot = significant_before_in(tokens, last) orelse return null;
    if (!field_dot(tokens[dot])) return null;
    if (significant_before_in(tokens, dot) == null) return null;

    return tokens[0..dot];
}

fn is_identifier(text: []const u8) bool {
    assert(text.len > 0);

    for (text) |byte| {
        if (!scan.is_identifier_part(byte)) return false;
    }

    return true;
}
