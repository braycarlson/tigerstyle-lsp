const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_types = @import("go_types.zig");
const Context = @import("context.zig");
const GoLists = @import("go_lists.zig");
const GoView = scylla.go.View;
const Type = go_types.Type;

const Alternative = struct {
    expression: GoView,
    step_count: u32,
};

const Constant = enum {
    integer,
    rune,
    float,
    complex,
    text,

    fn of(literal: []const u8) Constant {
        assert(literal.len > 0);
        assert(literal.len <= std.math.maxInt(u32));

        return switch (scylla.go.ast.literal_class(literal)) {
            .number => of_number(literal),
            .rune => .rune,
            .text => .text,
        };
    }

    fn of_number(literal: []const u8) Constant {
        assert(literal.len > 0);

        if (literal[literal.len - 1] == 'i') return .complex;

        const is_hexadecimal = std.ascii.startsWithIgnoreCase(literal, "0x");
        const marks = if (is_hexadecimal) ".pP" else ".eE";
        const constant: Constant = if (std.mem.findAny(u8, literal, marks) == null)
            .integer
        else
            .float;

        assert(constant != .text);

        return constant;
    }

    fn type_of(constant: Constant) Type {
        const name = switch (constant) {
            .complex => "complex128",
            .float => "float64",
            .integer => "int",
            .rune => "rune",
            .text => "string",
        };

        assert(name.len > 0);

        return .of(&.{ .predeclared = name });
    }
};

const Found = union(enum) {
    constant: Constant,
    expression: GoView,
    held: Type,
    unknown,

    fn spelled(context: *const Context, node: ?GoView) Found {
        if (node) |view| assert(view.index() < context.front.node_count());

        const view = node orelse return .unknown;

        return .{ .held = go_types.spelled(context, view) orelse return .unknown };
    }
};

const Leveled = struct {
    constant: Constant,
    step_count: u32,
};

const Step = union(enum) {
    address,
    element,
    key,
    member: []const u8,
    pointee,
    received,
    result: u32,
    sliced,
    stored,
    value,
};

const Walk = struct {
    alternative_count: u32,
    alternatives: [alternative_count_max]Alternative,
    constant: ?Leveled,
    context: *const Context,
    step_count: u32,
    steps: [step_count_max]Step,

    fn after(walk: *Walk, step: *const Step, operand: ?GoView) Found {
        assert(walk.step_count <= step_count_max);

        const next = operand orelse return .unknown;
        if (walk.step_count == step_count_max) return .unknown;

        walk.steps[walk.step_count] = step.*;
        walk.step_count += 1;

        return .{ .expression = next };
    }

    fn alternative_next(walk: *Walk) ?GoView {
        assert(walk.constant != null);
        assert(walk.alternative_count <= alternative_count_max);

        if (walk.alternative_count == 0) return null;

        const alternative = &walk.alternatives[walk.alternative_count - 1];
        if (alternative.step_count != walk.step_count) return null;

        walk.alternative_count -= 1;

        return alternative.expression;
    }

    fn applied(walk: *const Walk, base: *const Type) ?Type {
        assert(walk.step_count <= step_count_max);
        assert(base.pointer_count <= go_types.spelling_depth_max);

        var held = base.*;

        for (0..walk.step_count) |index| {
            const step = walk.steps[walk.step_count - 1 - index];

            held = stepped(walk.context, &held, &step) orelse return null;
        }

        return held;
    }

    fn assigned(walk: *Walk, name: GoView, scope: u32) Found {
        assert(name.kind() == .ident);
        assert(scope < walk.context.front.bindings().scope_count());

        const statement = name.parent().?;
        var computed: GoLists.Row = undefined;
        const row = listed(walk.context, name, &computed);
        const mark = row.mark orelse return .unknown;
        if (statement.token_kind(mark) != .colon_equal) return .unknown;

        const place = row.place_of(name) orelse return .unknown;

        if (place.first.kind() == .type_assert_expr) {
            const is_open = place.first.children().count() == 1;

            if (is_open) return walk.switched(place.first, scope);
        }

        const value = place.value orelse return walk.shared(&place);

        return walk.after(&.stored, value);
    }

    fn builtin_of(walk: *Walk, call: GoView, name: []const u8) Found {
        assert(call.kind() == .call_expr);
        assert(name.len > 0);

        const context = walk.context;
        const builtin = std.meta.stringToEnum(Builtin, name) orelse {
            return .spelled(context, call.child_first());
        };

        var arguments = call.as_call().?.arguments();
        const first = arguments.next() orelse return .unknown;

        switch (builtin) {
            .append => return .{ .expression = first },
            .cap, .copy, .len => return .{ .held = .of(&.{ .predeclared = "int" }) },
            .make => return .spelled(context, first),
            .max, .min => {
                for (0..arguments.remaining) |_| {
                    const other = arguments.next() orelse break;
                    if (!walk.push_alternative(other)) return .unknown;
                }

                return .{ .expression = first };
            },
            .new => {
                if (!go_types.names_a_type(context, first)) {
                    if (imported_by(context, first) != null) return .unknown;

                    return walk.after(&.address, first);
                }

                const held = go_types.spelled(context, first) orelse return .unknown;

                return .{ .held = .{
                    .head = held.head,
                    .pointer_count = held.pointer_count + 1,
                } };
            },
            .clear, .close, .complex, .delete, .imag, .panic, .print, .println, .real, .recover => {
                return .unknown;
            },
        }
    }

    fn called(walk: *Walk, call: GoView, index: u32) Found {
        assert(call.kind() == .call_expr);

        const context = walk.context;
        const callee = without_parentheses(call.child_first() orelse return .unknown);

        if (callee.kind() == .ident) {
            const resolution = go_types.resolution_of(context, callee) orelse return .unknown;

            switch (resolution) {
                .bound => {},
                .builtin => return walk.builtin_of(call, callee.text(context.source)),
                .external, .maybe, .unresolved => return .unknown,
            }
        }

        if (imported_by(context, callee)) |imported| {
            if (go_types.standard_type_named(&imported)) |held| return .{ .held = held };
        } else {
            if (go_types.names_a_type(context, callee)) return .spelled(context, callee);
        }

        return walk.after(&.{ .result = index }, callee);
    }

    fn declared(walk: *Walk, name: GoView) Found {
        assert(name.kind() == .ident);

        const context = walk.context;
        const resolution = go_types.resolution_of(context, name) orelse return .unknown;

        const index = switch (resolution) {
            .bound => |index| index,
            .builtin => return predeclared(name.text(context.source)),
            .external, .maybe, .unresolved => return .unknown,
        };

        const binding = context.front.bindings().at(index);
        if (binding.node >= context.front.node_count()) return .unknown;

        const declaring = context.view(binding.node).go;
        const parent = declaring.parent() orelse return .unknown;

        return switch (parent.kind()) {
            .assign_stmt => walk.assigned(declaring, binding.scope),
            .field => .spelled(context, parent.as_field().?.type_of()),
            .func_type => .{ .held = .of(&.{ .shape = parent }) },
            .range_stmt => walk.ranged(declaring),
            .value_spec => walk.specified(declaring, binding.class == .constant),
            else => .unknown,
        };
    }

    fn elided(walk: *Walk, literal: GoView) Found {
        assert(literal.kind() == .composite_lit);

        const parent = literal.parent() orelse return .unknown;
        if (parent.kind() == .composite_lit) return walk.after(&.element, parent);
        if (parent.kind() != .key_value_expr) return .unknown;

        const first = parent.child_first() orelse return .unknown;
        const is_key = first.index() == literal.index();

        return walk.after(if (is_key) &.key else &.element, parent.parent());
    }

    fn found_at(walk: *Walk, node: GoView) Found {
        assert(node.index() < walk.context.front.node_count());

        const context = walk.context;

        switch (node.kind()) {
            .basic_lit => return .{ .constant = .of(node.text(context.source)) },
            .binary_expr => return walk.joined(node),
            .call_expr => return walk.called(node, 0),
            .composite_lit => {
                if (node.token_kind(node.token_start()) == .brace_open) return walk.elided(node);
                return .spelled(context, node.literal_type());
            },
            .func_lit => return .spelled(context, node.child_first_of(.func_type)),
            .ident => return walk.declared(node),
            .index_expr => return walk.after(&.element, node.child_first()),
            .index_list_expr, .paren_expr => {
                return .{ .expression = node.child_first() orelse return .unknown };
            },
            .selector_expr => {
                if (imported_by(context, node)) |imported| {
                    return .{ .held = go_types.standard_of(&.{
                        .holder = "",
                        .name = imported.name,
                        .path = imported.path,
                    }) orelse return .unknown };
                }

                const member = node.children().last() orelse return .unknown;

                return walk.after(&.{ .member = member.text(context.source) }, node.child_first());
            },
            .slice_expr => return walk.after(&.sliced, node.child_first()),
            .star_expr => return walk.after(&.pointee, node.child_first()),
            .type_assert_expr => {
                if (node.children().count() < 2) return .unknown;
                return .spelled(context, node.children().last());
            },
            .unary_expr => return walk.prefixed(node),
            else => return .unknown,
        }
    }

    fn join(walk: *Walk, constant: Constant) void {
        assert(walk.step_count <= step_count_max);
        assert(walk.alternative_count <= alternative_count_max);

        var widest = constant;

        if (walk.constant) |*held| {
            if (held.step_count == walk.step_count) {
                const is_wider = @backingInt(held.constant) > @backingInt(constant);

                if (is_wider) widest = held.constant;
            }
        }

        walk.constant = .{ .constant = widest, .step_count = walk.step_count };
    }

    fn joined(walk: *Walk, node: GoView) Found {
        assert(node.kind() == .binary_expr);

        const left = node.child_first() orelse return .unknown;

        switch (operator_of(node) orelse return .unknown) {
            .ampersand_ampersand,
            .bang_equal,
            .bar_bar,
            .equal_equal,
            .greater,
            .greater_equal,
            .less,
            .less_equal,
            => return .{ .held = .of(&.{ .predeclared = "bool" }) },
            .greater_greater, .less_less => return .{ .expression = left },
            else => {
                const right = node.children().last() orelse return .unknown;

                if (!walk.push_alternative(right)) return .unknown;

                return .{ .expression = left };
            },
        }
    }

    fn prefixed(walk: *Walk, node: GoView) Found {
        assert(node.kind() == .unary_expr);

        const operand = node.child_first() orelse return .unknown;

        return switch (operator_of(node) orelse return .unknown) {
            .ampersand => walk.after(&.address, operand),
            .arrow => walk.after(&.received, operand),
            .bang => .{ .held = .of(&.{ .predeclared = "bool" }) },
            else => .{ .expression = operand },
        };
    }

    fn push_alternative(walk: *Walk, expression: GoView) bool {
        assert(walk.alternative_count <= alternative_count_max);

        if (walk.alternative_count == alternative_count_max) return false;

        walk.alternatives[walk.alternative_count] = .{
            .expression = expression,
            .step_count = walk.step_count,
        };

        walk.alternative_count += 1;

        return true;
    }

    fn ranged(walk: *Walk, name: GoView) Found {
        assert(name.kind() == .ident);

        const statement = name.parent().?;
        const keyword = statement.token_first(.range_keyword) orelse return .unknown;
        const is_first = statement.child_first().?.index() == name.index();
        var children = statement.children();

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (child.token_start() < keyword) continue;
            return walk.after(if (is_first) &.key else &.value, child);
        }

        return .unknown;
    }

    fn shared(walk: *Walk, place: *const GoLists.Place) Found {
        assert(place.index < place.name_count);

        const value = without_parentheses(place.first);

        switch (value.kind()) {
            .call_expr => return walk.called(value, place.index),
            .index_expr, .type_assert_expr, .unary_expr => {
                if (place.index == 0) return .{ .expression = value };
                return .{ .held = .of(&.{ .predeclared = "bool" }) };
            },
            else => return .unknown,
        }
    }

    fn specified(walk: *Walk, name: GoView, is_constant: bool) Found {
        assert(name.kind() == .ident);

        const specification = name.parent().?;

        assert(specification.kind() == .value_spec);

        var computed: GoLists.Row = undefined;
        const row = listed(walk.context, name, &computed);
        if (row.typed) |typed| return .spelled(walk.context, typed);

        const place = row.place_of(name) orelse return .unknown;
        const value = place.value orelse return walk.shared(&place);

        if (is_constant) return .{ .expression = value };
        return walk.after(&.stored, value);
    }

    fn switched(walk: *Walk, assertion: GoView, scope: u32) Found {
        assert(assertion.kind() == .type_assert_expr);
        assert(scope < walk.context.front.bindings().scope_count());

        const context = walk.context;
        const node = context.front.bindings().scope_at(scope).node;
        if (node >= context.front.node_count()) return .unknown;

        const clause = context.view(node).go;
        const operand: Found = .{ .expression = assertion.child_first() orelse return .unknown };
        if (clause.kind() != .case_clause) return operand;

        const colon = clause.token_first(.colon) orelse return operand;
        var children = clause.children();
        const only = children.next() orelse return operand;
        if (only.token_start() > colon) return operand;

        if (children.next()) |other| {
            if (other.token_start() < colon) return operand;
        }

        if (std.mem.eql(u8, only.text(context.source), "nil")) return operand;
        return .spelled(context, only);
    }

    fn type_of(walk: *Walk, expression: GoView) ?Type {
        assert(walk.step_count == 0);
        assert(expression.index() < walk.context.front.node_count());

        var current = expression;

        for (0..expression_count_max) |_| {
            switch (walk.found_at(current)) {
                .constant => |constant| {
                    walk.join(constant);

                    current = walk.alternative_next() orelse {
                        return walk.applied(&walk.constant.?.constant.type_of());
                    };
                },
                .expression => |next| current = next,
                .held => |held| return walk.applied(&held),
                .unknown => return null,
            }
        }

        return null;
    }
};

const Builtin = enum {
    append,
    cap,
    clear,
    close,
    complex,
    copy,
    delete,
    imag,
    len,
    make,
    max,
    min,
    new,
    panic,
    print,
    println,
    real,
    recover,
};

const alternative_count_max: u32 = 16;
const expression_count_max: u32 = 256;
const parenthesis_depth_max: u32 = 64;
const step_count_max: u32 = 64;

pub fn type_of(context: *const Context, expression: GoView) ?Type {
    assert(context.front.language == .go);
    assert(expression.index() < context.front.node_count());

    var walk: Walk = .{
        .alternative_count = 0,
        .alternatives = undefined,
        .constant = null,
        .context = context,
        .step_count = 0,
        .steps = undefined,
    };

    return walk.type_of(expression);
}

fn imported_by(context: *const Context, node: GoView) ?go_types.Imported {
    assert(context.front.language == .go);

    if (node.kind() != .selector_expr) return null;
    return go_types.imported_by(context, node);
}

fn listed(context: *const Context, name: GoView, computed: *GoLists.Row) *GoLists.Row {
    assert(name.kind() == .ident);

    if (context.go_lists()) |lists| return lists.row_of(name);

    computed.* = .of(name);

    return computed;
}

fn operator_of(node: GoView) ?scylla.go.Kind {
    assert(node.kind() == .binary_expr or node.kind() == .unary_expr);

    var positions = node.positions();

    for (0..node.tokens.len) |_| {
        const position = positions.next() orelse return null;
        const kind = node.token_kind(position);

        if (!kind.is_trivia()) return kind;
    }

    return null;
}

fn predeclared(name: []const u8) Found {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "iota")) return .{ .constant = .integer };
    if (!scylla.scan.word_in(&.{ "false", "true" }, name)) return .unknown;
    return .{ .held = .of(&.{ .predeclared = "bool" }) };
}

fn stepped(context: *const Context, held: *const Type, step: *const Step) ?Type {
    assert(context.front.language == .go);
    assert(held.pointer_count <= go_types.spelling_depth_max);

    switch (step.*) {
        .address => {
            if (held.pointer_count == go_types.spelling_depth_max) return null;
            return .{ .head = held.head, .pointer_count = held.pointer_count + 1 };
        },
        .element => return go_types.element_of(context, held),
        .key => return go_types.key_of(context, held),
        .member => |name| return go_types.member_of(context, held, name),
        .pointee => return go_types.pointee_of(context, held),
        .received => return go_types.received_of(context, held),
        .result => |index| return go_types.result_of(context, held, index),
        .sliced => return go_types.sliced_of(context, held),
        .stored => return held.*,
        .value => return go_types.value_of(context, held),
    }
}

fn without_parentheses(node: GoView) GoView {
    assert(node.index() > 0);

    var current = node;

    for (0..parenthesis_depth_max) |_| {
        if (current.kind() != .paren_expr) return current;

        current = current.child_first() orelse return current;
    }

    return current;
}
