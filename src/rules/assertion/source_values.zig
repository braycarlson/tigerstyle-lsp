const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const JavascriptView = scylla.javascript.View;
const OdinView = scylla.odin.View;
const PythonView = scylla.python.View;
const scan = scylla.scan;
const View = scylla.View;

pub const Choice = struct {
    first: View,
    second: View,
};

pub const Member = struct {
    base: View,
    indexed: bool,
};

pub const Operands = struct {
    left: View,
    right: View,
};

pub const Special = enum { attributes, class, plain };

pub const Value = union(enum) {
    address: View,
    call: View.Call,
    choice: Choice,
    copied: View,
    fresh,
    listed,
    member: Member,
    name,
    part: View,
    pointee: View,
    receiver,
    same: View,
    unknown,
};

pub const attributes_name = "__dict__";
const address_operator = "&";
const choosing_operators = [_][]const u8{ "??", "??=", "or", "or_else", "||", "||=" };
const class_name = "__class__";
const conditional_word = "if";
const constant_names = [_][]const u8{ "Infinity", "NaN", "undefined" };
const operand_count_max: u32 = 64;
const passing_operators = [_][]const u8{ "&&", "&&=", "and" };
const receive_operator = "<-";

pub fn child_at(view: View, ordinal: u32) ?View {
    assert(view.index() < view.node_count());
    assert(ordinal < operand_count_max);

    var children = view.children();

    for (0..ordinal) |_| _ = children.next() orelse return null;

    return children.next();
}

pub fn names_an_import(context: *const Context, view: View) bool {
    assert(view.index() < context.front.node_count());

    if (value_of(context, view) != .name) return false;

    const bindings = context.front.bindings();
    const found = context.reference_at(view.span().offset) orelse return false;

    return switch (bindings.reference_at(found).resolution) {
        .bound => |index| bindings.at(index).class == .import,
        else => false,
    };
}

pub fn operator_between(context: *const Context, operands: *const Operands) []const u8 {
    assert(operands.left.index() < operands.right.index());
    assert(operands.right.token_start() < context.tokens.len);

    const operator = context.significant_before(operands.right.token_start()) orelse return "";

    return context.text(context.tokens[operator]);
}

pub fn special_member(context: *const Context, view: View) Special {
    assert(view.index() < context.front.node_count());
    assert(view.token_start() < view.token_end());

    const is_an_attribute = switch (view) {
        .python => |held| held.kind() == .attribute,
        .go, .javascript, .odin, .rust, .zig => false,
    };

    if (!is_an_attribute) return .plain;

    const name = context.text(context.tokens[view.token_end() - 1]);

    if (std.mem.eql(u8, name, attributes_name)) return .attributes;
    return if (std.mem.eql(u8, name, class_name)) .class else .plain;
}

pub fn value_of(context: *const Context, view: View) Value {
    assert(view.index() < context.front.node_count());
    assert(view.span().end() <= context.source.len);

    return switch (view) {
        .go => |held| go_value(context, held),
        .javascript => |held| script_value(context, held),
        .odin => |held| odin_value(context, held),
        .python => |held| python_value(context, held),
        .rust, .zig => .unknown,
    };
}

fn call_of(view: View) Value {
    assert(view.index() < view.node_count());

    const call = view.as_call() orelse return .unknown;

    return .{ .call = call };
}

fn choice_of(sides: *const [2]?View) Value {
    const left = sides[0] orelse return .unknown;
    const right = sides[1] orelse return .unknown;

    assert(left.index() < right.index());
    assert(right.index() < right.node_count());

    return .{ .choice = .{ .first = left, .second = right } };
}

fn chosen_by_operator(context: *const Context, view: View) Value {
    assert(view.index() < context.front.node_count());

    var children = view.children();
    const first = children.next() orelse return .unknown;
    const next = children.next() orelse return .unknown;
    const last = view.children().last() orelse return .unknown;
    const operator = operator_between(context, &.{ .left = first, .right = next });

    assert(first.index() < last.index());

    if (scan.word_in(&passing_operators, operator)) return .{ .same = last };
    if (scan.word_in(&choosing_operators, operator)) return choice_of(&.{ first, last });
    return .fresh;
}

fn go_value(context: *const Context, held: GoView) Value {
    assert(context.front.language == .go);
    assert(held.index() < context.front.node_count());

    const view: View = .{ .go = held };

    return switch (held.kind()) {
        .basic_lit, .binary_expr, .composite_lit, .func_lit => .fresh,
        .call_expr => call_of(view),
        .ident => .name,
        .index_expr => member_of(view, true),
        .paren_expr, .type_assert_expr => same_as(view.child_first()),
        .selector_expr => member_of(view, false),
        .slice_expr => if (view.child_first()) |base| .{ .part = base } else .unknown,
        .star_expr => if (view.child_first()) |base| .{ .pointee = base } else .unknown,
        .unary_expr => {
            const operator = context.text(context.tokens[view.token_start()]);
            const operand = view.child_first() orelse return .unknown;

            if (std.mem.eql(u8, operator, address_operator)) return .{ .address = operand };
            if (std.mem.eql(u8, operator, receive_operator)) return .unknown;
            return .fresh;
        },
        else => .unknown,
    };
}

fn member_of(view: View, indexed: bool) Value {
    assert(view.index() < view.node_count());

    const base = view.child_first() orelse return .unknown;

    assert(base.index() > view.index());

    return .{ .member = .{ .base = base, .indexed = indexed } };
}

fn odin_choice(context: *const Context, view: View) Value {
    assert(context.front.language == .odin);
    assert(view.odin.kind() == .ternary_expression);

    const first = child_at(view, 0) orelse return .unknown;
    const second = child_at(view, 1) orelse return .unknown;
    const operator = operator_between(context, &.{ .left = first, .right = second });
    const is_conditional = std.mem.eql(u8, operator, conditional_word);

    return choice_of(&.{ if (is_conditional) first else second, child_at(view, 2) });
}

fn odin_member(context: *const Context, view: View) Value {
    assert(context.front.language == .odin);
    assert(view.odin.kind() == .member_expression);

    const base = view.child_first() orelse return .unknown;
    if (context.tokens[view.token_start()].is_punctuation(.dot)) return .fresh;

    const member = child_at(view, 1) orelse return .{ .same = base };

    return switch (member.odin.kind()) {
        .call_expression => call_of(member),
        .cast_expression => .{ .same = base },
        else => member_of(view, false),
    };
}

fn odin_value(context: *const Context, held: OdinView) Value {
    assert(context.front.language == .odin);
    assert(held.index() < context.front.node_count());

    const view: View = .{ .odin = held };

    return switch (held.kind()) {
        .address => if (view.child_first()) |base| .{ .pointee = base } else .unknown,
        .binary_expression => chosen_by_operator(context, view),
        .boolean,
        .character_node,
        .float_node,
        .map,
        .matrix,
        .nil,
        .number_node,
        .procedure,
        .string,
        .@"struct",
        .uninitialized,
        => .fresh,
        .call_expression => {
            const callee = view.child_first() orelse return .unknown;
            const converts = callee.odin.kind() == .cast_expression;

            return if (converts) same_as(view.children().last()) else call_of(view);
        },
        .cast_expression => same_as(child_at(view, 1)),
        .identifier_node => .name,
        .index_expression => member_of(view, true),
        .member_expression => odin_member(context, view),
        .or_break_expression,
        .or_continue_expression,
        .or_return_expression,
        .parenthesized_expression,
        => same_as(view.child_first()),
        .slice_expression => if (view.child_first()) |base| .{ .part = base } else .unknown,
        .ternary_expression => odin_choice(context, view),
        .unary_expression => {
            const operator = context.text(context.tokens[view.token_start()]);
            const operand = view.child_first() orelse return .unknown;
            const is_address = std.mem.eql(u8, operator, address_operator);

            return if (is_address) .{ .address = operand } else .fresh;
        },
        else => .unknown,
    };
}

fn python_value(context: *const Context, held: PythonView) Value {
    assert(context.front.language == .python);
    assert(held.index() < context.front.node_count());

    const view: View = .{ .python = held };

    return switch (held.kind()) {
        .attribute => member_of(view, false),
        .await, .parenthesized => same_as(view.child_first()),
        .bin_op,
        .compare,
        .constant,
        .dict,
        .dict_comp,
        .generator_exp,
        .joined_str,
        .lambda,
        .list_comp,
        .set_comp,
        .unary_op,
        => .fresh,
        .bool_op => chosen_by_operator(context, view),
        .call => call_of(view),
        .if_exp => choice_of(&.{ view.child_first(), child_at(view, 2) }),
        .list, .set, .tuple => .listed,
        .name_node => .name,
        .named_expr => same_as(view.children().last()),
        .subscript => {
            const base = view.child_first() orelse return .unknown;
            const index = child_at(view, 1) orelse return .unknown;

            return if (index.python.kind() == .slice)
                .{ .copied = base }
            else
                member_of(view, true);
        },
        else => .unknown,
    };
}

fn same_as(view: ?View) Value {
    const held = view orelse return .unknown;

    assert(held.index() < held.node_count());

    return .{ .same = held };
}

fn script_value(context: *const Context, held: JavascriptView) Value {
    assert(held.index() < context.front.node_count());
    assert(held.span().end() <= context.source.len);

    const view: View = .{ .javascript = held };

    return switch (held.kind()) {
        .array => .listed,
        .arrow_function,
        .class,
        .false,
        .function_expression,
        .generator_function,
        .jsx_element,
        .jsx_self_closing_element,
        .new_expression,
        .null,
        .number_node,
        .object,
        .regex_node,
        .string_node,
        .template_string,
        .true,
        .unary_expression,
        .undefined,
        .update_expression,
        => .fresh,
        .as_expression,
        .await_expression,
        .instantiation_expression,
        .non_null_expression,
        .parenthesized_expression,
        .satisfies_expression,
        => same_as(view.child_first()),
        .assignment_expression, .sequence_expression, .type_assertion => {
            return same_as(view.children().last());
        },
        .augmented_assignment_expression, .binary_expression => chosen_by_operator(context, view),
        .call_expression => call_of(view),
        .identifier_node => {
            const is_constant = scan.word_in(&constant_names, view.text(context.source));

            return if (is_constant) .fresh else .name;
        },
        .member_expression => member_of(view, false),
        .subscript_expression => member_of(view, true),
        .super, .this => .receiver,
        .ternary_expression => choice_of(&.{ child_at(view, 1), child_at(view, 2) }),
        else => .unknown,
    };
}
