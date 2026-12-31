const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const literal_values = @import("literal_values.zig");
const naming = @import("../naming.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const Context = @import("../context.zig");
const Declaration = scylla.View.Declaration;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;

pub const Amount = enum {
    other,
    positive_constant,
    zero,
};

const Constant = union(enum) {
    float: f64,
    integer: i128,
    sized,
};

const EvaluationError = error{NotConstant};

const Operator = enum {
    add,
    divide,
    divide_floor,
    group,
    multiply,
    shift_left,
    shift_right,
    subtract,

    fn precedence(operator: Operator, language: scylla.Language) u8 {
        assert(operator != .group);
        assert(language != .markup);

        const shifts_bind_tightly = language == .go or language == .odin;

        return switch (operator) {
            .divide, .divide_floor, .multiply => 2,
            .add, .subtract => 1,
            .shift_left, .shift_right => if (shifts_bind_tightly) 2 else 0,
            .group => unreachable,
        };
    }
};

const Frame = struct {
    cursor: u32,
    end: u32,
    opened: bool,
};

const Evaluation = struct {
    context: *const Context,
    expects_operand: bool = true,
    frame_count: u32 = 0,
    frames: [frame_count_max]Frame = undefined,
    operator_count: u32 = 0,
    operators: [stack_depth_max]Operator = undefined,
    value_count: u32 = 0,
    values: [stack_depth_max]Constant = undefined,

    fn run(evaluation: *Evaluation, range: TokenRange) EvaluationError!Constant {
        assert(evaluation.frame_count == 0);
        assert(range.start <= range.end);

        try evaluation.frame_push(range, false);

        for (0..step_count_max) |_| {
            const frame = &evaluation.frames[evaluation.frame_count - 1];

            const index = evaluation.significant_next(frame) orelse {
                try evaluation.frame_pop();

                if (evaluation.frame_count > 0) continue;

                try evaluation.reduce(operator_none);

                if (evaluation.value_count != 1) return error.NotConstant;
                return evaluation.values[0];
            };

            frame.cursor = index + 1;

            if (evaluation.expects_operand) {
                try evaluation.operand_read(index);
            } else {
                try evaluation.operator_read(index);
            }
        }

        return error.NotConstant;
    }

    fn significant_next(evaluation: *const Evaluation, frame: *const Frame) ?u32 {
        const tokens = evaluation.context.tokens;

        assert(frame.end <= tokens.len);
        assert(frame.cursor <= frame.end);

        for (tokens[frame.cursor..frame.end], frame.cursor..) |token, index| {
            if (Token.is_significant(token.kind)) return @intCast(index);
        }

        return null;
    }

    fn frame_push(evaluation: *Evaluation, range: TokenRange, opened: bool) EvaluationError!void {
        assert(range.start <= range.end);
        assert(evaluation.frame_count <= frame_count_max);

        if (evaluation.frame_count == frame_count_max) return error.NotConstant;
        if (opened) try evaluation.operator_push(.group);

        evaluation.frames[evaluation.frame_count] = .{
            .cursor = range.start,
            .end = range.end,
            .opened = opened,
        };
        evaluation.frame_count += 1;
    }

    fn frame_pop(evaluation: *Evaluation) EvaluationError!void {
        assert(evaluation.frame_count > 0);
        assert(evaluation.frame_count <= frame_count_max);

        if (evaluation.expects_operand) return error.NotConstant;

        evaluation.frame_count -= 1;

        if (evaluation.frames[evaluation.frame_count].opened) try evaluation.group_close();
    }

    fn group_close(evaluation: *Evaluation) EvaluationError!void {
        assert(evaluation.operator_count > 0);
        assert(!evaluation.expects_operand);

        try evaluation.reduce(operator_none);

        if (evaluation.operator_count == 0) return error.NotConstant;

        evaluation.operator_count -= 1;

        assert(evaluation.operators[evaluation.operator_count] == .group);
    }

    fn operator_push(evaluation: *Evaluation, operator: Operator) EvaluationError!void {
        assert(evaluation.operator_count <= stack_depth_max);
        assert(evaluation.frame_count <= frame_count_max);

        if (evaluation.operator_count == stack_depth_max) return error.NotConstant;

        evaluation.operators[evaluation.operator_count] = operator;
        evaluation.operator_count += 1;
    }

    fn value_push(evaluation: *Evaluation, value: *const Constant) EvaluationError!void {
        assert(evaluation.value_count <= stack_depth_max);
        assert(evaluation.expects_operand);

        if (evaluation.value_count == stack_depth_max) return error.NotConstant;

        evaluation.values[evaluation.value_count] = value.*;
        evaluation.value_count += 1;
        evaluation.expects_operand = false;
    }

    fn reduce(evaluation: *Evaluation, incoming: ?Operator) EvaluationError!void {
        assert(evaluation.operator_count <= stack_depth_max);
        assert(evaluation.value_count <= stack_depth_max);

        const language = evaluation.context.front.language;

        for (0..stack_depth_max) |_| {
            if (evaluation.operator_count == 0) return;

            const operator = evaluation.operators[evaluation.operator_count - 1];
            if (operator == .group) return;

            if (incoming) |next| {
                if (operator.precedence(language) < next.precedence(language)) return;
            }

            if (evaluation.value_count < 2) return error.NotConstant;

            const right = evaluation.values[evaluation.value_count - 1];
            const left = evaluation.values[evaluation.value_count - 2];

            evaluation.operator_count -= 1;
            evaluation.value_count -= 1;

            evaluation.values[evaluation.value_count - 1] = try applied(language, operator, &.{
                .left = left,
                .right = right,
            });
        }
    }

    fn operator_read(evaluation: *Evaluation, index: u32) EvaluationError!void {
        const context = evaluation.context;

        assert(index < context.tokens.len);
        assert(!evaluation.expects_operand);

        const token = context.tokens[index];

        if (token.is_punctuation(.paren_close)) return evaluation.group_close();
        if (evaluation.type_cast_skipped(index)) return;

        const operator = operator_of(context.text(token)) orelse return error.NotConstant;

        try evaluation.reduce(operator);
        try evaluation.operator_push(operator);

        evaluation.expects_operand = true;
    }

    fn type_cast_skipped(evaluation: *Evaluation, index: u32) bool {
        const context = evaluation.context;

        assert(index < context.tokens.len);
        assert(evaluation.frame_count > 0);

        if (context.front.language != .rust) return false;
        if (!std.mem.eql(u8, context.text(context.tokens[index]), as_word)) return false;

        const frame = &evaluation.frames[evaluation.frame_count - 1];
        const type_index = evaluation.significant_next(frame) orelse return false;
        const type_name = context.text(context.tokens[type_index]);
        if (!support.is_primitive_type(context, type_name)) return false;

        frame.cursor = type_index + 1;

        return true;
    }

    fn operand_read(evaluation: *Evaluation, index: u32) EvaluationError!void {
        const context = evaluation.context;

        assert(index < context.tokens.len);
        assert(evaluation.expects_operand);

        const token = context.tokens[index];

        if (token.is_punctuation(.paren_open)) return evaluation.operator_push(.group);

        if (token.kind == .number) {
            const held = literal_values.number(context.front.language, context.text(token)) orelse
                return error.NotConstant;

            return evaluation.value_push(&(switch (held) {
                .float => |float| .{ .float = float },
                .integer => |integer| .{ .integer = integer },
                .boolean, .null_value, .string, .undefined_value => unreachable,
            }));
        }

        if (token.kind != .identifier) return error.NotConstant;

        return evaluation.name_read(index);
    }

    fn name_read(evaluation: *Evaluation, index: u32) EvaluationError!void {
        const context = evaluation.context;
        const frame = &evaluation.frames[evaluation.frame_count - 1];

        assert(context.tokens[index].kind == .identifier);
        assert(frame.end <= context.tokens.len);

        const last = path_last(context, .{ .end = frame.end, .start = index });
        const name = context.text(context.tokens[last]);

        if (scan.word_in(&size_functions, name)) {
            const open = paren_next(context, .{ .end = frame.end, .start = last + 1 }) orelse
                return error.NotConstant;

            const close = context.pairs.partner_of(open) orelse return error.NotConstant;
            if (close >= frame.end) return error.NotConstant;

            frame.cursor = close + 1;

            return evaluation.value_push(&.sized);
        }

        if (last + 1 < frame.end) {
            if (context.tokens[last + 1].is_punctuation(.paren_open)) {
                const range: TokenRange = .{ .end = frame.end, .start = index };

                const argument = cast_argument(context, range, last) orelse
                    return error.NotConstant;

                frame.cursor = context.pairs.partner_of(last + 1).? + 1;

                return evaluation.frame_push(argument, true);
            }
        }

        frame.cursor = last + 1;

        if (names_a_duration(context, .{ .first = index, .last = last })) {
            return evaluation.value_push(&.sized);
        }

        const initializer = if (last == index)
            constant_initializer(context, index)
        else
            member_initializer(context, .{ .end = last + 1, .start = index });

        return evaluation.frame_push(initializer orelse return error.NotConstant, true);
    }
};

const MemberSearch = struct {
    base: u32,
    name: []const u8,
};

const as_word = "as";
const duration_units = [_][]const u8{
    "Hour",
    "Microsecond",
    "Millisecond",
    "Minute",
    "Nanosecond",
    "Second",
};
const final_word = "Final";
const frame_count_max: u32 = 16;
const name_step_max: u32 = 16;
const operator_none: ?Operator = null;
const self_type_word = "Self";
const shift_max: i128 = 126;
const size_functions = [_][]const u8{
    "@alignOf",
    "@bitSizeOf",
    "@sizeOf",
    "Sizeof",
    "align_of",
    "size_of",
};
const stack_depth_max: u32 = 32;
const step_count_max: u32 = 256;
const this_call = "@This()";
const time_module = "time";
const zig_type_casts = [_][]const u8{"@as"};
const zig_value_casts = [_][]const u8{
    "@floatCast",
    "@floatFromInt",
    "@intCast",
    "@truncate",
};

pub fn amount_of(context: *const Context, range: TokenRange) Amount {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var evaluation: Evaluation = .{ .context = context };
    const constant = evaluation.run(range) catch |failure| switch (failure) {
        error.NotConstant => return .other,
    };

    return switch (constant) {
        .float => |held| if (held > 0) .positive_constant else if (held == 0) .zero else .other,
        .integer => |held| if (held > 0) .positive_constant else if (held == 0) .zero else .other,
        .sized => .positive_constant,
    };
}

fn operator_of(text: []const u8) ?Operator {
    assert(text.len <= std.math.maxInt(u32));
    if (text.len == 0) return null;

    if (std.mem.eql(u8, text, "*")) return .multiply;
    if (std.mem.eql(u8, text, "+")) return .add;
    if (std.mem.eql(u8, text, "-")) return .subtract;
    if (std.mem.eql(u8, text, "/")) return .divide;
    if (std.mem.eql(u8, text, "//")) return .divide_floor;
    if (std.mem.eql(u8, text, "<<")) return .shift_left;
    if (std.mem.eql(u8, text, ">>")) return .shift_right;
    return null;
}

fn applied(
    language: scylla.Language,
    operator: Operator,
    pair: *const struct { left: Constant, right: Constant },
) EvaluationError!Constant {
    assert(operator != .group);
    assert(language != .markup);
    if (pair.left == .float) assert(std.math.isFinite(pair.left.float));
    if (pair.right == .float) assert(std.math.isFinite(pair.right.float));

    if (pair.left == .sized) {
        return sized_applied(operator, &.{ .left = pair.left, .right = pair.right });
    }

    if (pair.right == .sized) {
        return sized_applied(operator, &.{ .left = pair.left, .right = pair.right });
    }

    const are_whole = pair.left == .integer and pair.right == .integer;

    if (are_whole) {
        const divides_whole = language != .javascript and language != .python and
            language != .typescript;

        const holds_whole = operator != .divide or divides_whole;

        if (holds_whole) {
            return integers_applied(operator, &.{
                .left = pair.left.integer,
                .right = pair.right.integer,
            });
        }
    }

    const left_float = float_of(&pair.left);
    const right_float = float_of(&pair.right);

    const held = switch (operator) {
        .add => left_float + right_float,
        .divide => if (right_float == 0) return error.NotConstant else left_float / right_float,
        .multiply => left_float * right_float,
        .subtract => left_float - right_float,
        .divide_floor, .group, .shift_left, .shift_right => return error.NotConstant,
    };

    if (!std.math.isFinite(held)) return error.NotConstant;
    return .{ .float = held };
}

fn sized_applied(
    operator: Operator,
    pair: *const struct { left: Constant, right: Constant },
) EvaluationError!Constant {
    assert(pair.left == .sized or pair.right == .sized);
    assert(operator != .group);

    const other = if (pair.left == .sized) pair.right else pair.left;

    const is_positive = switch (other) {
        .float => |held| held > 0,
        .integer => |held| held > 0,
        .sized => true,
    };

    if (!is_positive) return error.NotConstant;

    return switch (operator) {
        .add, .multiply => .sized,
        .shift_left => if (pair.left == .sized) .sized else error.NotConstant,
        .divide, .divide_floor, .group, .shift_right, .subtract => error.NotConstant,
    };
}

fn shift_count(amount: i128) EvaluationError!u7 {
    if (amount < 0) return error.NotConstant;
    if (amount > shift_max) return error.NotConstant;

    const count: u7 = @intCast(amount);

    assert(count <= shift_max);
    assert(count == amount);

    return count;
}

fn integers_applied(
    operator: Operator,
    pair: *const struct { left: i128, right: i128 },
) EvaluationError!Constant {
    assert(operator != .group);
    assert(@TypeOf(pair.left, pair.right) == i128);

    const held = switch (operator) {
        .add => std.math.add(i128, pair.left, pair.right),
        .divide => std.math.divTrunc(i128, pair.left, pair.right),
        .divide_floor => std.math.divFloor(i128, pair.left, pair.right),
        .group => unreachable,
        .multiply => std.math.mul(i128, pair.left, pair.right),
        .shift_left => std.math.shlExact(i128, pair.left, try shift_count(pair.right)),
        .shift_right => pair.left >> try shift_count(pair.right),
        .subtract => std.math.sub(i128, pair.left, pair.right),
    } catch return error.NotConstant;

    return .{ .integer = held };
}

fn float_of(constant: *const Constant) f64 {
    assert(constant.* != .sized);

    return switch (constant.*) {
        .float => |held| held,
        .integer => |held| @floatFromInt(held),
        .sized => unreachable,
    };
}

fn path_last(context: *const Context, range: TokenRange) u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var last = range.start;

    for (0..name_step_max) |_| {
        if (last + 2 >= range.end) break;
        if (!joins_names(context, context.tokens[last + 1])) break;
        if (context.tokens[last + 2].kind != .identifier) break;

        last += 2;
    }

    assert(last < range.end);

    return last;
}

fn joins_names(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.tokens.len > 0);

    return token.is_punctuation(.dot) or context.is_path_separator(token);
}

fn paren_next(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    for (context.tokens[range.start..range.end], range.start..) |token, index| {
        if (token.is_punctuation(.paren_open)) return @intCast(index);
    }

    return null;
}

fn cast_argument(context: *const Context, range: TokenRange, last: u32) ?TokenRange {
    assert(last >= range.start);
    assert(context.tokens[last + 1].is_punctuation(.paren_open));

    const open = last + 1;
    const close = context.pairs.partner_of(open) orelse return null;
    if (close <= open) return null;
    if (close >= range.end) return null;

    const name = context.text(context.tokens[last]);
    const inner: TokenRange = .{ .end = close, .start = open + 1 };

    return switch (context.front.language) {
        .go => if (last == range.start) go: {
            break :go if (support.is_primitive_type(context, name)) inner else null;
        } else null,
        .odin => if (support.is_primitive_type(context, name)) inner else null,
        .zig => zig: {
            if (scan.word_in(&zig_value_casts, name)) break :zig inner;
            if (!scan.word_in(&zig_type_casts, name)) break :zig null;

            for (context.tokens[inner.start..inner.end], inner.start..) |token, index| {
                if (token.is_punctuation(.comma)) {
                    break :zig .{ .end = close, .start = @intCast(index + 1) };
                }
            }

            break :zig null;
        },
        .css, .javascript, .markup, .python, .rust, .typescript => null,
    };
}

fn names_a_duration(context: *const Context, pair: struct { first: u32, last: u32 }) bool {
    assert(pair.first <= pair.last);
    assert(pair.last < context.tokens.len);

    if (context.front.language != .go) return false;
    if (pair.last != pair.first + 2) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[pair.first]), time_module)) return false;

    return scan.word_in(&duration_units, context.text(context.tokens[pair.last]));
}

fn constant_initializer(context: *const Context, index: u32) ?TokenRange {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const bound = shape.binding_of(context, context.tokens[index].span()) orelse return null;
    return binding_initializer(context, bound);
}

fn binding_initializer(context: *const Context, bound: u32) ?TokenRange {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());

    const binding = bindings.at(bound);
    if (binding.node >= context.front.node_count()) return null;

    switch (binding.class) {
        .constant, .local, .other => {},
        .type => if (context.front.language != .odin) return null,
        .field, .function, .import, .method, .parameter, .variant => return null,
    }

    const declaring = context.view(binding.node).declaring_of();
    const declaration = declaring.as_declaration() orelse
        return associated_initializer(context, declaring);

    const is_fixed = switch (context.front.language) {
        .python => python_constant(context, bound),
        .rust => !declaration.is_mutable(),
        else => declaration.is_constant(),
    };

    if (!is_fixed) return null;

    const value = initializer_span(context, declaration) orelse return null;

    if (!declares_one_name(context, .{ .end = value.offset, .start = declaring.span().offset })) {
        return null;
    }

    return .{
        .end = context.lexer_index_from(value.end()),
        .start = context.lexer_index_from(value.offset),
    };
}

fn associated_initializer(context: *const Context, declaring: View) ?TokenRange {
    assert(declaring.index() < context.front.node_count());
    assert(declaring.span().end() <= context.source.len);

    if (declaring != .rust) return null;
    if (declaring.rust.kind() != .impl_item_const) return null;

    const span = declaring.span();
    const start = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());

    for (context.tokens[start..end], start..) |token, index| {
        if (!token.is_punctuation(.assign)) continue;

        const semicolon = context.tokens[end - 1].is_punctuation(.semicolon);

        return .{ .end = end - @intFromBool(semicolon), .start = @intCast(index + 1) };
    }

    return null;
}

fn initializer_span(context: *const Context, declaration: Declaration) ?Span {
    assert(declaration.view.span().end() <= context.source.len);
    assert(declaration.view.span().length > 0);

    const whole = declaration.view.span();

    if (declaration.value()) |value| return value.span();
    if (context.front.language != .odin) return null;

    const tokens = context.tokens_in(whole);

    for (0..tokens.len) |step| {
        const token = tokens[tokens.len - 1 - step];
        if (!token.is_punctuation(.colon)) continue;
        if (token.end() >= whole.end()) return null;
        return .{ .length = whole.end() - token.end(), .offset = token.end() };
    }

    return null;
}

fn declares_one_name(context: *const Context, bounds: struct { end: u32, start: u32 }) bool {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= context.source.len);

    for (context.tokens_in(.{
        .length = bounds.end - bounds.start,
        .offset = bounds.start,
    })) |token| {
        if (token.is_punctuation(.comma)) return false;
        if (token.kind == .block_start) return false;
    }

    return true;
}

fn python_constant(context: *const Context, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(bound < bindings.count());

    const binding = bindings.at(bound);
    const name = context.mangled_text(binding.name);

    if (!naming.is_screaming(context.span_text(binding.name))) {
        if (!annotated_final(context, bound)) return false;
    }

    var pending = bindings.binding_newest(binding.scope, &.{
        .name = name,
        .source = context.source,
    });

    for (0..bindings.count()) |_| {
        const index = pending orelse break;
        if (bindings.at(index).name.offset != binding.name.offset) return false;

        pending = bindings.binding_older(index, &.{ .name = name, .source = context.source });
    }

    var references = bindings.references_of(bound);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (!reference.is_store) continue;
        if (reference.name.offset != binding.name.offset) return false;
    }

    return true;
}

fn annotated_final(context: *const Context, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(bound < bindings.count());

    const binding = bindings.at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const declaring = context.view(binding.node).declaring_of();
    const declaration = declaring.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;
    const start = binding.name.end();
    const end = value.span().offset;
    if (start >= end) return false;

    for (context.tokens_in(.{ .length = end - start, .offset = start })) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), final_word)) return true;
    }

    return false;
}

fn member_initializer(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.end != range.start + 3) return null;

    const bindings = context.front.bindings();
    const search: MemberSearch = .{
        .base = range.start,
        .name = context.text(context.tokens[range.end - 1]),
    };

    if (search.name.len == 0) return null;

    var namesakes = context.names().bindings_named(search.name);

    for (0..bindings.count()) |_| {
        const bound = namesakes.next() orelse return null;
        if (!is_member_of(context, &search, bound)) continue;
        return binding_initializer(context, bound);
    }

    return null;
}

fn is_member_of(context: *const Context, search: *const MemberSearch, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());
    assert(search.base < context.tokens.len);

    const member = bindings.at(bound);
    if (member.class != .constant) return false;
    if (!std.mem.eql(u8, context.span_text(member.name), search.name)) return false;

    const scope = bindings.scope_at(member.scope);
    if (scope.node >= context.front.node_count()) return false;

    const base = context.tokens[search.base];
    const container = context.view(scope.node);

    switch (context.front.language) {
        .rust => {
            if (!std.mem.eql(u8, context.text(base), self_type_word)) return false;
            if (scope.class == .module) return false;

            const span = container.span();
            return span.offset <= base.offset and base.end() <= span.end();
        },
        .zig => {
            if (scope.class != .type) return false;

            const owner = shape.binding_of(context, base.span()) orelse return false;
            const row = bindings.at(owner);
            if (row.class != .constant) return false;
            if (row.node >= context.front.node_count()) return false;

            const declaring = context.view(row.node).declaring_of();
            const declaration = declaring.as_declaration() orelse return false;
            const value = declaration.value() orelse return false;
            if (std.mem.eql(u8, context.span_text(value.span()), this_call)) {
                return row.scope == member.scope;
            }

            return value.index() == container.index();
        },
        .css, .go, .javascript, .markup, .odin, .python, .typescript => return false,
    }
}
