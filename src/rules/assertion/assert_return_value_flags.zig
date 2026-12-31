const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const support = @import("../support.zig");
const Context = @import("../context.zig");
const OdinView = scylla.odin.View;
const RustView = scylla.rust.View;
const Token = scylla.Token;
const View = scylla.View;
const odin_types = @import("../odin_types.zig");
const rust_types = @import("../rust_types.zig");
const word_in = scylla.scan.word_in;

pub const Range = enum {
    bit,
    flag,
    unbounded,
};

const Leaf = enum {
    constant,
    flag,
    number,
    unknown,
};

const Pending = struct {
    cast: bool,
    combined: bool,
    named: bool,
    negated: bool,
    node: View,
};

const Route = enum {
    cast,
    combination,
    group,
    name,
    negation,
};

const Evaluation = struct {
    context: *const Context,
    count: u32,
    current: Pending,
    doubtful: bool,
    pending: [pending_count_max]Pending,

    fn follow(evaluation: *Evaluation, route: Route, node: ?View) ?Leaf {
        assert(evaluation.count <= pending_count_max);

        var next = evaluation.current;

        next.node = node orelse return .unknown;

        assert(next.node.index() < evaluation.context.front.node_count());

        switch (route) {
            .cast => {
                if (next.named) return .number;
                if (next.negated) return .number;

                next.cast = true;
            },
            .combination => next.combined = true,
            .group => {},
            .name => next.named = true,
            .negation => next.negated = true,
        }

        if (evaluation.count == pending_count_max) {
            evaluation.doubtful = true;
        } else {
            evaluation.pending[evaluation.count] = next;
            evaluation.count += 1;
        }

        return null;
    }

    fn follow_odin(evaluation: *Evaluation, route: Route, node: ?OdinView) ?Leaf {
        assert(evaluation.context.front.language == .odin);
        assert(evaluation.count <= pending_count_max);

        return evaluation.follow(route, .{ .odin = node orelse return .unknown });
    }

    fn follow_rust(evaluation: *Evaluation, route: Route, node: ?RustView) ?Leaf {
        assert(evaluation.context.front.language == .rust);
        assert(evaluation.count <= pending_count_max);

        return evaluation.follow(route, .{ .rust = node orelse return .unknown });
    }

    fn take(evaluation: *Evaluation) bool {
        assert(evaluation.count <= pending_count_max);

        if (evaluation.count == 0) return false;

        evaluation.count -= 1;
        evaluation.current = evaluation.pending[evaluation.count];

        assert(evaluation.count < pending_count_max);

        return true;
    }
};

const arm_count_max: u32 = 1 << 10;
const bitwise_operators = [_][]const u8{ "&", "&~", "^", "|", "~" };
const flag_macros = [_][]const u8{ "cfg", "matches" };

const flag_operators = [_][]const u8{
    "!=",
    "&&",
    "<",
    "<=",
    "==",
    ">",
    ">=",
    "||",
};

const flag_types_odin = [_][]const u8{ "b16", "b32", "b64", "b8", "bool" };
const flag_type_rust = "bool";
const pending_count_max: u32 = 32;
const step_count_max: u32 = 128;

pub fn range_of(context: *const Context, operand: []const Token) Range {
    assert(operand.len > 0);
    assert(operand[operand.len - 1].end() <= context.source.len);

    switch (context.front.language) {
        .odin => {},
        .rust => if (closes_a_macro_call(context, operand[0])) return .bit,
        .css, .go, .javascript, .markup, .python, .typescript, .zig => return .unbounded,
    }

    const node = node_spanning(context, operand) orelse return .unbounded;

    var evaluation: Evaluation = .{
        .context = context,
        .count = 0,
        .current = .{
            .cast = false,
            .combined = false,
            .named = false,
            .negated = false,
            .node = node,
        },
        .doubtful = false,
        .pending = undefined,
    };

    for (0..step_count_max) |_| {
        if (leaf_of(&evaluation)) |leaf| {
            const held = evaluation.current;
            const is_changeable = held.combined or held.named or held.negated;

            switch (leaf) {
                .constant => if (is_changeable) return .unbounded,
                .flag => if (!held.cast) return .flag,
                .number => return .unbounded,
                .unknown => if (!held.negated) {
                    evaluation.doubtful = true;
                },
            }
        }

        if (evaluation.take()) continue;
        return if (evaluation.doubtful) .unbounded else .bit;
    }

    return .unbounded;
}

fn closes_a_macro_call(context: *const Context, first: Token) bool {
    assert(context.front.language == .rust);
    assert(first.end() <= context.source.len);

    if (!std.mem.eql(u8, context.text(first), "!")) return false;

    const index = context.lexer_index_at(first.offset) orelse return false;
    const before = context.significant_before(index) orelse return false;

    return context.tokens[before].kind == .identifier;
}

fn is_number(node: OdinView) bool {
    assert(node.node < node.tree.count());

    return switch (node.kind()) {
        .character_node, .float_node, .number_node => true,
        else => false,
    };
}

fn leaf_of(evaluation: *Evaluation) ?Leaf {
    assert(evaluation.count <= pending_count_max);
    assert(evaluation.current.node.index() < evaluation.context.front.node_count());

    return switch (evaluation.current.node) {
        .odin => |held| odin_leaf(evaluation, held),
        .rust => |held| rust_leaf(evaluation, held),
        .go, .javascript, .python, .zig => .unknown,
    };
}

fn node_spanning(context: *const Context, operand: []const Token) ?View {
    assert(operand.len > 0);
    assert(operand[operand.len - 1].end() <= context.source.len);

    const count = context.front.node_count();
    const first = significant_first(operand) orelse return null;
    const last = significant_last(operand) orelse return null;
    const offset = operand[first].offset;
    var lower: u32 = 0;
    var remaining = count;

    for (0..@bitSizeOf(u32) + 1) |_| {
        if (remaining == 0) break;

        const half = remaining >> 1;
        const middle = lower + half;

        if (context.view(middle).span().offset < offset) {
            lower = middle + 1;
            remaining -= half + 1;
        } else {
            remaining = half;
        }
    }

    assert(remaining == 0);

    const end = operand[last].end();
    const upper = @min(count, lower + scylla.limits.parse_depth_max);

    for (lower..upper) |node| {
        const held = context.view(@intCast(node));
        if (held.span().offset != offset) return null;
        if (held.span().end() < end) return null;
        if (held.span().end() == end) return held;
    }

    return null;
}

fn odin_binary_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    assert(node.kind() == .binary_expression);
    assert(node.node < evaluation.context.front.node_count());

    const operator = operator_of(evaluation.context, node);
    if (word_in(&flag_operators, operator)) return .flag;

    const route: Route = if (std.mem.eql(u8, operator, "or_else"))
        .group
    else if (word_in(&bitwise_operators, operator))
        .combination
    else
        return .number;

    if (evaluation.follow_odin(route, node.child_first())) |leaf| return leaf;
    return evaluation.follow_odin(route, node.children().last());
}

fn odin_call_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    const context = evaluation.context;

    assert(node.kind() == .call_expression);
    assert(node.node < context.front.node_count());

    if (odin_types.returned_type(context, node)) |spelled| {
        return odin_typed_leaf(context, spelled);
    }

    var children = node.children();
    const callee = children.next() orelse return .unknown;
    const value = children.next() orelse return .unknown;
    if (children.next() != null) return .unknown;
    if (callee.kind() != .identifier_node) return .unknown;
    return odin_conversion_leaf(evaluation, &.{ .spelled = callee, .value = value });
}

fn odin_cast_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    assert(node.kind() == .cast_expression);
    assert(node.node < evaluation.context.front.node_count());

    const spelled = node.child_first_of(.type) orelse return .unknown;
    const value = node.children().last() orelse return .unknown;
    if (value.node == spelled.node) return .unknown;
    return odin_conversion_leaf(evaluation, &.{ .spelled = spelled, .value = value });
}

fn odin_conversion_leaf(
    evaluation: *Evaluation,
    conversion: *const struct { spelled: OdinView, value: OdinView },
) ?Leaf {
    assert(conversion.spelled.node < conversion.value.node);
    assert(conversion.value.node < evaluation.context.front.node_count());

    const typed = odin_typed_leaf(evaluation.context, conversion.spelled);

    return switch (typed) {
        .constant, .unknown => .unknown,
        .flag => .flag,
        .number => evaluation.follow_odin(.cast, conversion.value),
    };
}

fn odin_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    const context = evaluation.context;

    assert(context.front.language == .odin);
    assert(node.node < context.front.node_count());

    if (is_number(node)) return .constant;

    return switch (node.kind()) {
        .address, .parenthesized_expression => evaluation.follow_odin(.group, node.child_first()),
        .binary_expression => odin_binary_leaf(evaluation, node),
        .boolean, .in_expression => .flag,
        .call_expression => odin_call_leaf(evaluation, node),
        .cast_expression => odin_cast_leaf(evaluation, node),
        .identifier_node => odin_name_leaf(evaluation, node),
        .index_expression, .member_expression => leaf: {
            const spelled = odin_types.place_type(context, node) orelse break :leaf .unknown;

            break :leaf odin_typed_leaf(context, spelled);
        },
        .ternary_expression => odin_ternary_leaf(evaluation, node),
        .unary_expression => odin_unary_leaf(evaluation, node),
        else => .unknown,
    };
}

fn odin_name_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    const context = evaluation.context;

    assert(node.kind() == .identifier_node);
    assert(node.node < context.front.node_count());

    const binding = odin_types.binding_of(context, node) orelse return .unknown;

    if (odin_types.declared_type(context, binding)) |spelled| {
        return odin_typed_leaf(context, spelled);
    }

    return evaluation.follow_odin(.name, odin_types.initializer_of(context, binding));
}

fn odin_ternary_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    assert(node.kind() == .ternary_expression);
    assert(node.node < evaluation.context.front.node_count());

    const tested_first = std.mem.eql(u8, operator_of(evaluation.context, node), "?");
    var children = node.children();
    const first = children.next() orelse return .unknown;
    const second = children.next() orelse return .unknown;
    const last = children.next() orelse return .unknown;

    if (evaluation.follow_odin(.group, if (tested_first) second else first)) |leaf| return leaf;
    return evaluation.follow_odin(.group, last);
}

fn odin_typed_leaf(context: *const Context, spelled: OdinView) Leaf {
    assert(context.front.language == .odin);
    assert(spelled.node < context.front.node_count());

    const name = odin_types.primitive_name(context, spelled) orelse return .unknown;
    if (word_in(&flag_types_odin, name)) return .flag;
    if (support.is_primitive_type(context, name)) return .number;
    return .unknown;
}

fn odin_unary_leaf(evaluation: *Evaluation, node: OdinView) ?Leaf {
    assert(node.kind() == .unary_expression);
    assert(node.node < evaluation.context.front.node_count());

    const operand = node.child_first();
    const operator = operator_of(evaluation.context, node);
    if (std.mem.eql(u8, operator, "!")) return .flag;
    if (std.mem.eql(u8, operator, "~")) return evaluation.follow_odin(.combination, operand);
    return .number;
}

fn operator_of(context: *const Context, node: anytype) []const u8 {
    assert(node.node < context.front.node_count());

    var positions = node.positions();
    const first = context.front_token(positions.next() orelse return "").span();
    const second = context.front_token(positions.next() orelse
        return context.span_text(first)).span();

    assert(first.end() <= second.offset);

    if (first.end() != second.offset) return context.span_text(first);
    return context.source[first.offset..second.end()];
}

fn rust_arms_leaf(evaluation: *Evaluation, node: RustView) ?Leaf {
    assert(node.kind() == .expr_if or node.kind() == .expr_match);
    assert(node.node < evaluation.context.front.node_count());

    if (node.kind() == .expr_if) {
        const other = node.child_at(2) orelse return .unknown;
        if (evaluation.follow_rust(.group, node.child_at(1))) |leaf| return leaf;
        return evaluation.follow_rust(.group, other);
    }

    var arms = node.children_of(.arm);

    for (0..arm_count_max) |_| {
        const arm = arms.next() orelse return null;
        if (evaluation.follow_rust(.group, arm.children().last())) |leaf| return leaf;
    }

    return .unknown;
}

fn rust_binary_leaf(evaluation: *Evaluation, node: RustView) ?Leaf {
    assert(node.kind() == .expr_binary);
    assert(node.node < evaluation.context.front.node_count());

    const operator = operator_of(evaluation.context, node);
    if (word_in(&flag_operators, operator)) return .flag;
    if (!word_in(&bitwise_operators, operator)) return .number;
    if (evaluation.follow_rust(.combination, node.child_first())) |leaf| return leaf;
    return evaluation.follow_rust(.combination, node.child_at(1));
}

fn rust_call_leaf(evaluation: *Evaluation, node: RustView) ?Leaf {
    const context = evaluation.context;

    assert(node.kind() == .expr_call or node.kind() == .expr_method_call);
    assert(node.node < context.front.node_count());

    if (rust_types.returned_name(context, node)) |name| return rust_type_leaf(context, name);
    if (node.kind() == .expr_method_call) return .unknown;

    const callee = node.child_first() orelse return .unknown;
    if (callee.kind() != .expr_path) return .unknown;

    const binding = rust_types.binding_of(context, callee) orelse return .unknown;
    const closure = rust_types.initializer_of(context, binding) orelse return .unknown;
    if (closure.kind() != .expr_closure) return .unknown;
    return evaluation.follow_rust(.name, closure.children().last());
}

fn rust_leaf(evaluation: *Evaluation, node: RustView) ?Leaf {
    const context = evaluation.context;

    assert(context.front.language == .rust);
    assert(node.node < context.front.node_count());

    return switch (node.kind()) {
        .block => evaluation.follow_rust(.group, rust_tail_of(context, node)),
        .expr_binary => rust_binary_leaf(evaluation, node),
        .expr_block, .expr_unsafe => evaluation.follow_rust(.group, node.child_first_of(.block)),
        .expr_call, .expr_method_call => rust_call_leaf(evaluation, node),
        .expr_cast => evaluation.follow_rust(.cast, node.child_first()),
        .expr_field, .expr_index => leaf: {
            const spelled = rust_types.place_type(context, node) orelse break :leaf .unknown;

            break :leaf rust_typed_leaf(context, spelled);
        },
        .expr_group, .expr_paren => evaluation.follow_rust(.group, node.child_first()),
        .expr_if, .expr_match => rust_arms_leaf(evaluation, node),
        .expr_lit => rust_literal_leaf(node),
        .expr_macro => rust_macro_leaf(context, node),
        .expr_path => rust_name_leaf(evaluation, node),
        .expr_unary => rust_unary_leaf(evaluation, node),
        else => .unknown,
    };
}

fn rust_literal_leaf(node: RustView) Leaf {
    assert(node.kind() == .expr_lit);
    assert(node.node < node.tree.count());

    const literal = node.child_first() orelse return .unknown;

    return switch (literal.kind()) {
        .lit_bool => .flag,
        .lit_byte, .lit_char, .lit_float, .lit_int => .constant,
        else => .unknown,
    };
}

fn rust_macro_leaf(context: *const Context, node: RustView) Leaf {
    assert(node.kind() == .expr_macro);
    assert(node.node < context.front.node_count());

    const macro = node.child_first_of(.macro) orelse return .unknown;
    const path = macro.child_first_of(.path) orelse return .unknown;
    if (rust_types.binding_of(context, path) != null) return .unknown;

    const segment = path.children().last() orelse return .unknown;
    if (word_in(&flag_macros, context.span_text(segment.span()))) return .flag;
    return .unknown;
}

fn rust_name_leaf(evaluation: *Evaluation, node: RustView) ?Leaf {
    const context = evaluation.context;

    assert(node.kind() == .expr_path);
    assert(node.node < context.front.node_count());

    const binding = rust_types.binding_of(context, node) orelse return .unknown;

    if (rust_types.declared_type(context, binding)) |spelled| {
        return rust_typed_leaf(context, spelled);
    }

    return evaluation.follow_rust(.name, rust_types.initializer_of(context, binding));
}

fn rust_tail_of(context: *const Context, block: RustView) ?RustView {
    assert(block.kind() == .block);
    assert(block.node < context.front.node_count());

    const last = block.children().last() orelse return null;
    const after = context.lexer_index_from(last.span().end());

    if (after < context.tokens.len) {
        if (context.tokens[after].is_punctuation(.semicolon)) return null;
    }

    return last;
}

fn rust_type_leaf(context: *const Context, name: []const u8) Leaf {
    assert(context.front.language == .rust);
    assert(name.len > 0);

    if (std.mem.eql(u8, name, flag_type_rust)) return .flag;
    if (support.is_primitive_type(context, name)) return .number;
    return .unknown;
}

fn rust_typed_leaf(context: *const Context, spelled: RustView) Leaf {
    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    return rust_type_leaf(
        context,
        rust_types.primitive_name(context, spelled) orelse
            return .unknown,
    );
}

fn rust_unary_leaf(evaluation: *Evaluation, node: RustView) ?Leaf {
    assert(node.kind() == .expr_unary);
    assert(node.node < evaluation.context.front.node_count());

    const operand = node.child_first();
    const operator = operator_of(evaluation.context, node);
    if (std.mem.eql(u8, operator, "!")) return evaluation.follow_rust(.negation, operand);
    if (std.mem.eql(u8, operator, "*")) return evaluation.follow_rust(.group, operand);
    return .number;
}

fn significant_first(operand: []const Token) ?usize {
    assert(operand.len > 0);
    assert(operand.len <= std.math.maxInt(u32));

    for (operand, 0..) |token, index| {
        if (Token.is_significant(token.kind)) return index;
    }

    return null;
}

fn significant_last(operand: []const Token) ?usize {
    assert(operand.len > 0);
    assert(operand.len <= std.math.maxInt(u32));

    for (0..operand.len) |step| {
        const index = operand.len - step - 1;

        assert(index < operand.len);

        const token = operand[index];
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.comma)) continue;
        return index;
    }

    return null;
}
