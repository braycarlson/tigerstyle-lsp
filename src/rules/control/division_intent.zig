const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const odin_types = @import("../odin_types.zig");
const rust_paths = @import("../rust_paths.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const FunctionView = scylla.View.Function;
const Language = scylla.Language;
const NameTokens = @import("../name_tokens.zig");
const OdinView = scylla.odin.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const ZigKind = scylla.zig.Kind;

const Capture = struct {
    pipe_open: u32,
    pointer: bool,
    slot: u32,
};

const Declared = struct {
    capture_mode: UnwrapMode = .direct,
    capture_pointer: bool = false,
    initializer: ?TokenRange,
    known: ?Operand = null,
    spelled: ?u32,
};

pub const Operand = enum {
    float,
    integer,
    literal,
    signed,
    unknown,
    unsigned,
};

const Operation = enum {
    divides,
    remainders,
};

const Reading = struct {
    count: u32,
    pending: [pending_max]TokenRange,

    fn pop(reading: *Reading) ?TokenRange {
        assert(reading.count <= pending_max);

        if (reading.count == 0) return null;

        reading.count -= 1;

        return reading.pending[reading.count];
    }

    fn push(reading: *Reading, range: TokenRange) void {
        assert(range.start <= range.end);
        assert(reading.count <= pending_max);

        if (reading.count == pending_max) return;

        reading.pending[reading.count] = range;
        reading.count += 1;
    }
};

const UnsignedItem = struct {
    mode: UnwrapMode,
    range: TokenRange,
};

const UnsignedWork = struct {
    count: u32,
    pending: [pending_max]UnsignedItem,

    fn pop(work: *UnsignedWork) ?UnsignedItem {
        assert(work.count <= pending_max);

        if (work.count == 0) return null;

        work.count -= 1;

        return work.pending[work.count];
    }

    fn push(work: *UnsignedWork, item: UnsignedItem) bool {
        assert(item.range.start <= item.range.end);
        assert(work.count <= pending_max);

        if (work.count == pending_max) return false;

        work.pending[work.count] = item;
        work.count += 1;

        return true;
    }
};

pub const UnwrapMode = enum {
    deref,
    direct,
    index,
    optional,
};

const ViewBefore = struct {
    context: *const Context,
    offset: u32,

    fn precedes(before: ViewBefore, position: u32) bool {
        assert(position < before.context.front.node_count());

        return before.context.view(position).span().offset < before.offset;
    }
};

const OperandScan = struct {
    kind: Operand,
    saw_literal: bool,
};

const DirectUnsignedState = struct {
    cursor: u32,
    expecting_value: bool = true,
    paren_depth: u32 = 0,
    saw_complement: bool = false,
    saw_subtraction: bool = false,
    saw_unsigned: bool = false,
    saw_value: bool = false,
};

const borrow_word = "&";
const parameter_count_max = scylla.limits.parameter_count_max;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Show your intent with respect to division. For example, use " ++
                "`@divExact()`, `@divFloor()` or `div_ceil()` to show the reader you've thought " ++
                "through all the interesting scenarios where rounding may be involved.\"",
        },
    },
    .code = "TS040",
    .default_on = false,
    .description = "Integer division names the way it rounds, because the remainder is " ++
        "discarded either way.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "division-intent",
    .severity = .information,
    .summary = "Say which way a division rounds",
    .url = "",
};

const balanced_operators = [_][]const u8{
    "!=",
    "*",
    "+",
    "-",
    "/",
    "<",
    "<=",
    "==",
    ">",
    ">=",
};

const as_builtin = "@as";
const bit_size_of_builtin = "@bitSizeOf";
const cap_word = "cap";
const cast_word = "as";
const deref_word = ".*";
const divide_assign_word = "/=";
const dot_mark = '.';

const float_argument_builtins = [_][]const u8{
    "@floatCast",
    "@intFromFloat",
};

const float_builtins = [_][]const u8{
    "@ceil",
    "@cos",
    "@exp",
    "@exp2",
    "@floor",
    "@log",
    "@log10",
    "@log2",
    "@round",
    "@sin",
    "@sqrt",
    "@tan",
    "@trunc",
};

const float_metadata_calls = [_][]const u8{
    "floatExponentBits",
    "floatExponentMax",
    "floatExponentMin",
    "floatFractionalBits",
    "floatMantissaBits",
};

const float_prefixes = [_][]const u8{"@float"};
const float_type_words = [_][]const u8{ "c_longdouble", "comptime_float" };

const math_constants = [_][]const u8{
    "deg_per_rad",
    "e",
    "ln10",
    "ln2",
    "log10e",
    "log2e",
    "phi",
    "pi",
    "rad_per_deg",
    "sqrt1_2",
    "sqrt2",
    "tau",
    "two_sqrtpi",
};

const math_module = "math";
const max_int_name = "maxInt";
const member_count = "count";
const member_length = "len";
const minus_word = "-";
const mutable_word = "mut";
const mul_add_builtin = "@mulAdd";
const negation_words = [_][]const u8{ "-", "-%" };
const odin_cast_words = [_][]const u8{ "cast", "transmute" };
const odin_copy_count_max: u32 = 16;
const odin_deref_word = "^";
const odin_signed_types = [_][]const u8{ "int", "rune" };
const odin_unsigned_types = [_][]const u8{ "byte", "uint", "uintptr" };
const pending_max: u32 = 32;
const plus_word = "+";
const radix_prefixes = [_][]const u8{ "0x", "0b", "0o" };
const reading_step_max: u32 = 64;
const remainder_assign_word = "%=";
const remainder_word = "%";
const rust_dividend_words = [_][]const u8{ "%", "*", "/", "as" };
const rust_postfix_words = [_][]const u8{ "?", "await" };
pub const self_type_builtin = "@This";
const size_of_builtin = "@sizeOf";
const spelling_step_max: u32 = 64;
const tilde_word = "~";
const type_word = "type";
const unwrap_word = "?";

const value_builtins = [_][]const u8{
    "@Vector",
    "@abs",
    "@as",
    "@max",
    "@min",
    "@mod",
    "@mulAdd",
    "@reduce",
    "@rem",
    "@select",
    "@shuffle",
    "@splat",
};

const vector_builtin = "@Vector";

pub fn run(context: *const Context, sink: *Sink) void {
    if (!context.conventions.division_names_rounding) return;

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        const operation = operation_of(context, token) orelse continue;
        const first = operand_start(context, index);
        const last = operand_end(context, index + 1);

        assert(first <= index);
        assert(last > index);

        if (!reports(context, operation, .{
            .first = first,
            .index = index,
            .last = last,
        })) continue;

        const span = division_span(context, .{ .first = first, .index = index, .last = last });

        switch (operation) {
            .divides => sink.report(
                span,
                "the division discards a remainder; name the way it rounds",
            ),
            .remainders => sink.report(
                span,
                "the remainder takes its sign from one operand; name whether it follows the " ++
                    "dividend or the divisor",
            ),
        }
    }
}

fn operation_of(context: *const Context, token: Token) ?Operation {
    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.slash)) return .divides;
    if (!token.is_punctuation(.other)) return null;

    const text = context.text(token);

    assert(text.len == token.length);

    if (std.mem.eql(u8, text, divide_assign_word)) return .divides;
    if (std.mem.eql(u8, text, remainder_word)) return .remainders;
    if (std.mem.eql(u8, text, remainder_assign_word)) return .remainders;
    return null;
}

fn reports(
    context: *const Context,
    operation: Operation,
    options: struct { first: u32, index: u32, last: u32 },
) bool {
    assert(options.first <= options.index);
    assert(options.index < options.last);

    const cast = casts_to_a_float(context, options.last);

    const left_start = left_operand_start(context, operation, .{
        .first = options.first,
        .index = options.index,
    });

    const left = operand_kind(context, .{ .end = options.index, .start = left_start });

    const right: Operand = if (cast) .float else operand_kind(context, .{
        .end = options.last,
        .start = options.index + 1,
    });

    if (!integer_operands(context, .{ .left = left, .right = right })) return false;
    if (reads_a_float(context, options.index)) return false;

    switch (operation) {
        .remainders => {
            if (left != .signed) return false;
            if (context.front.language != .zig) return true;

            return !comptime_non_negative_remainder(context, .{
                .first = options.first,
                .index = options.index,
                .last = options.last,
            });
        },
        .divides => {
            if (left != .unsigned) return true;
            if (options.index + 1 >= context.tokens.len) return true;
            return !is_shift(context, context.tokens[options.index + 1]);
        },
    }
}

fn left_operand_start(
    context: *const Context,
    operation: Operation,
    options: struct { first: u32, index: u32 },
) u32 {
    assert(options.first <= options.index);
    assert(options.index < context.tokens.len);

    if (context.front.language != .zig) return options.first;
    if (operation != .divides) return options.first;

    const start = value_start(context, options.index);

    assert(start <= options.index);

    return start;
}

fn comptime_non_negative_remainder(
    context: *const Context,
    options: struct { first: u32, index: u32, last: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.first <= options.index);
    assert(options.index < options.last);
    assert(options.last <= tokens.len);

    if (tokens[options.index].exact_kind(ZigKind) != .percent) return false;
    if (is_unary_negated(context, options.first)) return false;

    const left: TokenRange = .{ .end = options.index, .start = options.first };
    if (!range_is_comptime_non_negative(context, left, false)) return false;

    const right: TokenRange = .{ .end = options.last, .start = options.index + 1 };
    return range_is_comptime_non_negative(context, right, true);
}

fn is_unary_negated(context: *const Context, first: u32) bool {
    const tokens = context.tokens;

    assert(first < tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const previous = context.significant_before(first) orelse return false;
    if (!negates_a_value(context, tokens[previous])) return false;

    const before = context.significant_before(previous) orelse return true;
    if (closes_a_condition(context, before)) return true;
    return !ends_a_value(context, before);
}

fn range_is_comptime_non_negative(
    context: *const Context,
    operand: TokenRange,
    require_positive: bool,
) bool {
    assert(operand.start <= operand.end);
    assert(operand.end <= context.tokens.len);

    var reading: Reading = .{ .count = 0, .pending = @splat(.{ .end = 0, .start = 0 }) };

    reading.push(operand);

    for (0..reading_step_max) |_| {
        const range = reading.pop() orelse return true;
        if (!range_step_non_negative(context, range, require_positive, &reading)) return false;
    }

    return false;
}

fn range_step_non_negative(
    context: *const Context,
    range: TokenRange,
    require_positive: bool,
    reading: *Reading,
) bool {
    const tokens = context.tokens;

    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var expecting_value = true;
    var paren_depth: u32 = 0;
    var saw_value = false;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        if (!Token.is_significant(token.kind)) continue;

        if (expecting_value) {
            if (token.is_punctuation(.paren_open)) {
                paren_depth += 1;

                continue;
            }

            if (!accept_non_negative_value(context, index, require_positive, reading)) return false;

            expecting_value = false;
            saw_value = true;
        } else {
            if (token.is_punctuation(.paren_close)) {
                if (paren_depth == 0) return false;

                paren_depth -= 1;

                continue;
            }

            if (!is_comptime_non_negative_operator(token)) return false;

            expecting_value = true;
        }
    }

    if (paren_depth != 0) return false;
    if (expecting_value) return false;
    return saw_value;
}

fn accept_non_negative_value(
    context: *const Context,
    index: u32,
    require_positive: bool,
    reading: *Reading,
) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    const token = tokens[index];

    if (token.kind == .number) {
        const value = integer_literal_value(context.text(token)) orelse return false;

        if (!require_positive) return true;
        return value > 0;
    }

    if (token.kind == .identifier) return push_const_initializer(context, index, reading);
    return false;
}

fn push_const_initializer(context: *const Context, index: u32, reading: *Reading) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (is_member(context, index)) return false;
    if (continues_a_chain(context, index)) return false;
    if (calls_at(context, index)) return false;
    if (reading.count == pending_max) return false;

    const declaration_index = const_declaration_index(context, index) orelse return false;
    const declared = binding_at(context, declaration_index);
    const initializer = declared.initializer orelse return false;

    reading.push(initializer);

    return true;
}

fn is_comptime_non_negative_operator(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(Token.is_significant(token.kind));

    const exact = token.exact_kind(ZigKind) orelse return false;

    return switch (exact) {
        .less_less, .plus, .star => true,
        else => false,
    };
}

fn const_declaration_index(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (context.front.language == .zig) {
        const bindings = context.front.bindings();

        if (bindings.reference_bound_named(tokens[index].span())) |found| {
            const reference = bindings.reference_at(found);
            const binding = bindings.at(reference.resolution.bound);
            if (binding.class != .constant) return null;

            const declaration_index = context.lexer_index_at(binding.name.offset) orelse {
                return null;
            };

            if (declaration_index + 1 >= tokens.len) return null;

            const keyword = context.significant_before(declaration_index) orelse return null;
            if (!tokens[keyword].is_keyword(.constant)) return null;
            return declaration_index;
        }
    }

    return top_level_const_index(context, context.text(tokens[index]));
}

fn top_level_const_index(context: *const Context, name: []const u8) ?u32 {
    const tokens = context.tokens;

    assert(name.len > 0);
    assert(tokens.len <= std.math.maxInt(u32));

    var names = declared_in_file(context, name);

    for (0..tokens.len) |_| {
        const named = names.next() orelse return null;
        if (named == 0) continue;
        if (!tokens[named - 1].is_keyword(.constant)) continue;
        if (!opens_a_binding(context, named - 1)) continue;
        if (named + 1 >= tokens.len) return null;
        return named;
    }

    return null;
}

fn declared_in_file(context: *const Context, name: []const u8) NameTokens {
    assert(name.len > 0);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return context.division_names().of(context, &.{
        .name = name,
        .range = .{ .end = @intCast(context.tokens.len), .start = 0 },
        .role = .declared_in_file,
    });
}

fn integer_operands(
    context: *const Context,
    options: struct { left: Operand, right: Operand },
) bool {
    if (options.left == .float) return false;
    if (options.right == .float) return false;

    assert(options.left != .float);
    assert(options.right != .float);

    if (context.conventions.division_assumes_integers) return true;
    if (options.left == .integer) return true;
    if (options.right == .integer) return true;

    if (is_declared(options.left)) {
        if (is_declared(options.right)) return true;
    }

    if (is_declared(options.left)) {
        if (options.right == .literal) return true;
    }

    return options.left == .literal and is_declared(options.right);
}

fn is_declared(operand: Operand) bool {
    const declared = switch (operand) {
        .signed, .unsigned => true,
        .float, .integer, .literal, .unknown => false,
    };

    if (declared) assert(operand != .unknown);

    return declared;
}

fn operand_kind(context: *const Context, options: struct { end: u32, start: u32 }) Operand {
    assert(options.start <= options.end);
    assert(options.start <= context.tokens.len);

    const stop = @min(options.end, @as(u32, @intCast(context.tokens.len)));

    assert(stop <= context.tokens.len);

    if (stop <= options.start) return .unknown;

    const scanned = scan_operand_tokens(context, .{ .end = stop, .start = options.start });
    if (scanned.kind == .float) return .float;

    const compound = context.front.language == .zig and
        range_has_top_level_multiplicative(context, .{ .end = stop, .start = options.start });

    if (!compound) {
        const member = member_kind(context, .{ .start = options.start, .stop = stop });
        if (member != .unknown) return member;

        if (ends_with_zig_length(context, .{ .start = options.start, .stop = stop })) {
            return .unsigned;
        }
    }

    if (context.front.language == .zig) {
        if (zig_range_is_unsigned(context, .{ .end = stop, .start = options.start })) {
            return .unsigned;
        }
    }

    if (scanned.kind != .unknown) return scanned.kind;

    const literal_scanned = context.front.language == .odin and scanned.saw_literal;

    if (literal_scanned) {
        if (is_odin_integer_literal_operand(context, .{ .end = stop, .start = options.start })) {
            return .literal;
        }
    }

    if (stop != options.start + 1) return scanned.kind;
    if (context.tokens[options.start].kind != .identifier) return scanned.kind;
    return declared_kind(context, options.start);
}

fn scan_operand_tokens(context: *const Context, range: TokenRange) OperandScan {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var kind: Operand = .unknown;
    var nested_end: u32 = range.start;
    var saw_literal = false;

    for (context.tokens[range.start..range.end], range.start..) |token, position| {
        const offset: u32 = @intCast(position);
        if (offset < nested_end) continue;

        if (opens_an_index_or_arguments(context, .{ .offset = offset, .start = range.start })) {
            const close = context.pairs.partner_of(offset) orelse offset;

            assert(close >= offset);

            nested_end = close + 1;

            continue;
        }

        const text = context.text(token);
        if (is_float_token(token, text)) return .{ .kind = .float, .saw_literal = saw_literal };

        if (token.kind == .number) {
            if (context.front.language == .odin) {
                const stands_alone = range.start == offset or !names_a_tuple_field(context, offset);

                if (stands_alone) {
                    saw_literal = true;
                }

                continue;
            }
        }

        if (is_integer_token(context, token, .{
            .offset = offset,
            .start = range.start,
        })) kind = .integer;
    }

    assert(kind == .unknown or kind == .integer);

    return .{ .kind = kind, .saw_literal = saw_literal };
}

fn is_odin_integer_literal_operand(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const inner = peel_parens(context, range) orelse return false;
    if (inner.start + 1 != inner.end) return false;

    const token = context.tokens[inner.start];
    if (token.kind != .number) return false;
    return !number_is_float(context.text(token));
}

fn zig_range_is_unsigned(context: *const Context, operand: TokenRange) bool {
    assert(operand.start <= operand.end);
    assert(operand.end <= context.tokens.len);
    assert(context.front.language == .zig);

    if (operand.start >= operand.end) return false;
    if (is_zig_negated_before(context, operand.start)) return false;

    var work: UnsignedWork = .{
        .count = 0,
        .pending = @splat(.{ .mode = .direct, .range = .{ .end = 0, .start = 0 } }),
    };

    const pushed = work.push(.{ .mode = .direct, .range = operand });

    assert(pushed);

    for (0..reading_step_max) |_| {
        const item = work.pop() orelse return true;
        if (!zig_step_unsigned(context, item, &work)) return false;
    }

    return false;
}

fn is_zig_negated_before(context: *const Context, first: u32) bool {
    const tokens = context.tokens;

    assert(first < tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const previous = context.significant_before(first) orelse return false;
    if (!negates_a_value(context, tokens[previous])) return false;

    const before = context.significant_before(previous) orelse return true;
    if (tokens[before].kind == .number) return false;
    if (closes_a_condition(context, before)) return true;
    return !ends_a_value(context, before);
}

fn zig_step_unsigned(context: *const Context, item: UnsignedItem, work: *UnsignedWork) bool {
    assert(item.range.start <= item.range.end);
    assert(item.range.end <= context.tokens.len);

    const range = peel_parens(context, item.range) orelse return false;
    if (item.mode == .direct) return zig_step_direct_unsigned(context, range, work);
    return zig_step_unwrapped_unsigned(context, .{ .mode = item.mode, .range = range }, work);
}

fn peel_parens(context: *const Context, range: TokenRange) ?TokenRange {
    const tokens = context.tokens;

    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var current = trimmed_range(context, range) orelse return null;

    for (0..spelling_step_max) |_| {
        if (!tokens[current.start].is_punctuation(.paren_open)) return current;

        const close = context.pairs.partner_of(current.start) orelse return current;
        if (close + 1 != current.end) return current;

        current = trimmed_range(context, .{
            .end = close,
            .start = current.start + 1,
        }) orelse return null;
    }

    return current;
}

fn zig_step_direct_unsigned(
    context: *const Context,
    range: TokenRange,
    work: *UnsignedWork,
) bool {
    const tokens = context.tokens;

    assert(range.start < range.end);
    assert(range.end <= tokens.len);

    var state: DirectUnsignedState = .{ .cursor = range.start };

    for (0..range.end - range.start + 1) |_| {
        if (state.cursor >= range.end) break;

        const token = tokens[state.cursor];

        if (!Token.is_significant(token.kind)) {
            state.cursor += 1;

            continue;
        }

        if (state.expecting_value) {
            if (!zig_step_direct_value(context, range.end, &state, work)) return false;
        } else {
            if (!zig_step_direct_after(token, &state)) return false;
        }
    }

    if (state.paren_depth != 0) return false;
    if (state.expecting_value) return false;
    if (!state.saw_value) return false;
    if (state.saw_unsigned) return true;
    return !state.saw_subtraction and !state.saw_complement;
}

fn zig_step_direct_value(
    context: *const Context,
    end: u32,
    state: *DirectUnsignedState,
    work: *UnsignedWork,
) bool {
    assert(state.cursor < end);
    assert(state.expecting_value);

    const token = context.tokens[state.cursor];

    if (token.is_punctuation(.paren_open)) {
        state.paren_depth += 1;
        state.cursor += 1;

        return true;
    }

    if (token.exact_kind(ZigKind) == .tilde) {
        state.saw_complement = true;
        state.cursor += 1;

        return true;
    }

    if (token.kind == .number) {
        if (integer_literal_value(context.text(token)) == null) return false;

        state.expecting_value = false;
        state.saw_value = true;
        state.cursor += 1;

        return true;
    }

    if (token.kind != .identifier) return false;

    state.cursor = zig_consume_unsigned_atom(
        context,
        .{ .end = end, .start = state.cursor },
        work,
    ) orelse return false;

    state.expecting_value = false;
    state.saw_unsigned = true;
    state.saw_value = true;

    return true;
}

fn zig_step_direct_after(token: Token, state: *DirectUnsignedState) bool {
    assert(!state.expecting_value);
    assert(Token.is_significant(token.kind));

    if (token.is_punctuation(.paren_close)) {
        if (state.paren_depth == 0) return false;

        state.paren_depth -= 1;
        state.cursor += 1;

        return true;
    }

    if (!is_zig_unsigned_operator(token)) return false;
    if (is_zig_subtraction_operator(token)) state.saw_subtraction = true;

    state.expecting_value = true;
    state.cursor += 1;

    return true;
}

fn is_zig_subtraction_operator(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(Token.is_significant(token.kind));

    const exact = token.exact_kind(ZigKind) orelse return false;

    return switch (exact) {
        .minus, .minus_percent, .minus_pipe => true,
        else => false,
    };
}

fn zig_consume_unsigned_atom(
    context: *const Context,
    range: TokenRange,
    work: *UnsignedWork,
) ?u32 {
    assert(range.start < range.end);
    assert(context.tokens[range.start].kind == .identifier);

    if (std.mem.eql(u8, context.text(context.tokens[range.start]), as_builtin)) {
        return zig_consume_as_unsigned(context, range);
    }

    const atom_end = zig_atom_end(context, range) orelse return null;

    if (!zig_atom_is_unsigned(context, .{ .end = atom_end, .start = range.start }, work)) {
        return null;
    }

    return atom_end;
}

fn zig_consume_as_unsigned(context: *const Context, range: TokenRange) ?u32 {
    const tokens = context.tokens;

    assert(range.start < range.end);
    assert(std.mem.eql(u8, context.text(tokens[range.start]), as_builtin));

    const open = context.significant_after(range.start) orelse return null;
    if (open >= range.end) return null;
    if (!tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close >= range.end) return null;

    const first = call_argument_at(context, .{
        .close = close,
        .open = open,
        .slot = 0,
    }) orelse return null;

    if (argument_type_kind(context, first) != .unsigned) return null;

    const after = close + 1;

    assert(after > range.start);
    assert(after <= range.end);

    return after;
}

fn zig_atom_end(context: *const Context, range: TokenRange) ?u32 {
    const tokens = context.tokens;

    assert(range.start < range.end);
    assert(tokens[range.start].kind == .identifier);

    var cursor = range.start + 1;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        const token = tokens[cursor];

        if (token.is_punctuation(.dot)) {
            if (std.mem.eql(u8, context.text(token), deref_word)) {
                cursor += 1;

                continue;
            }

            if (token.length != 1) break;
            if (cursor + 1 >= range.end) return null;

            const next = tokens[cursor + 1];

            if (next.kind == .identifier) {
                cursor += 2;

                continue;
            }

            if (next.is_punctuation(.other)) {
                if (std.mem.eql(u8, context.text(next), unwrap_word)) {
                    cursor += 2;

                    continue;
                }
            }

            return null;
        }

        if (opens_a_group(token)) {
            const close = context.pairs.partner_of(cursor) orelse return null;
            if (close >= range.end) return null;

            cursor = close + 1;

            continue;
        }

        break;
    }

    assert(cursor > range.start);
    assert(cursor <= range.end);

    return cursor;
}

fn zig_atom_is_unsigned(context: *const Context, atom: TokenRange, work: *UnsignedWork) bool {
    const tokens = context.tokens;

    assert(atom.start < atom.end);
    assert(atom.end <= tokens.len);

    if (ends_with_zig_length(context, .{ .start = atom.start, .stop = atom.end })) return true;

    const last = atom.end - 1;
    const tail = tokens[last];

    if (tail.is_punctuation(.dot)) {
        if (!std.mem.eql(u8, context.text(tail), deref_word)) return false;
        if (last <= atom.start) return false;
        return work.push(.{ .mode = .deref, .range = .{ .end = last, .start = atom.start } });
    }

    if (tail.is_punctuation(.other)) {
        if (!std.mem.eql(u8, context.text(tail), unwrap_word)) return false;
        if (atom.end - atom.start < 3) return false;
        if (!tokens[last - 1].is_punctuation(.dot)) return false;
        if (tokens[last - 1].length != 1) return false;
        return work.push(.{
            .mode = .optional,
            .range = .{ .end = last - 1, .start = atom.start },
        });
    }

    if (tail.is_punctuation(.bracket_close)) {
        const open = context.pairs.open_of(last) orelse return false;
        if (open <= atom.start) return false;
        if (range_has_slice_dots(context, .{ .end = last, .start = open + 1 })) return false;
        return work.push(.{ .mode = .index, .range = .{ .end = open, .start = atom.start } });
    }

    if (tail.is_punctuation(.paren_close)) {
        return zig_call_is_unsigned(context, atom);
    }

    if (atom.start + 1 == atom.end) {
        return zig_name_is_unsigned(context, atom.start, .direct, work);
    }

    return member_kind(context, .{ .start = atom.start, .stop = atom.end }) == .unsigned;
}

fn zig_call_is_unsigned(context: *const Context, atom: TokenRange) bool {
    const tokens = context.tokens;

    assert(atom.start < atom.end);
    assert(tokens[atom.end - 1].is_punctuation(.paren_close));

    const close = atom.end - 1;
    const open = context.pairs.open_of(close) orelse return false;
    if (open <= atom.start) return false;

    const callee = open - 1;
    if (tokens[callee].kind != .identifier) return false;

    const name = context.text(tokens[callee]);

    if (callee == atom.start) {
        if (std.mem.eql(u8, name, size_of_builtin)) return true;
        if (std.mem.eql(u8, name, bit_size_of_builtin)) return true;
    }

    if (!std.mem.eql(u8, name, max_int_name)) return false;

    if (callee != atom.start) {
        if (!is_math_call(context, callee)) return false;
    }

    const first = call_argument_at(context, .{
        .close = close,
        .open = open,
        .slot = 0,
    }) orelse return false;

    return argument_type_kind(context, first) == .unsigned;
}

fn zig_step_unwrapped_unsigned(
    context: *const Context,
    item: UnsignedItem,
    work: *UnsignedWork,
) bool {
    const tokens = context.tokens;

    assert(item.mode != .direct);
    assert(item.range.start < item.range.end);

    const range = item.range;

    if (item.mode == .index) {
        const last = range.end - 1;

        if (tokens[last].is_punctuation(.bracket_close)) {
            const open = context.pairs.open_of(last) orelse return false;
            if (open <= range.start) return false;
            if (!range_has_slice_dots(context, .{ .end = last, .start = open + 1 })) return false;
            return work.push(.{ .mode = .index, .range = .{ .end = open, .start = range.start } });
        }
    }

    if (range.start + 1 == range.end) {
        if (tokens[range.start].kind != .identifier) return false;
        return zig_name_is_unsigned(context, range.start, item.mode, work);
    }

    return member_unwrapped_kind(context, range, item.mode) == .unsigned;
}

fn zig_name_is_unsigned(
    context: *const Context,
    index: u32,
    mode: UnwrapMode,
    work: *UnsignedWork,
) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const declared = declaration_of(context, index) orelse return false;

    if (declared.known) |kind| {
        if (mode == .direct) return !declared.capture_pointer and kind == .unsigned;
        if (mode == .deref) return declared.capture_pointer and kind == .unsigned;
        return false;
    }

    if (declared.spelled) |spelled| {
        return spelled_unwrapped_kind(context, spelled, mode) == .unsigned;
    }

    const initializer = declared.initializer orelse return false;

    if (declared.capture_pointer) {
        if (mode != .deref) return false;
        return work.push(.{ .mode = declared.capture_mode, .range = initializer });
    }

    if (declared.capture_mode != .direct) {
        if (mode != .direct) return false;
        return work.push(.{ .mode = declared.capture_mode, .range = initializer });
    }

    return work.push(.{ .mode = mode, .range = initializer });
}

fn is_zig_unsigned_operator(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(Token.is_significant(token.kind));

    if (token.is_punctuation(.slash)) return true;

    const exact = token.exact_kind(ZigKind) orelse return false;

    return switch (exact) {
        .ampersand,
        .caret,
        .greater_greater,
        .less_less,
        .less_less_pipe,
        .minus,
        .minus_percent,
        .minus_pipe,
        .percent,
        .pipe,
        .plus,
        .plus_percent,
        .plus_pipe,
        .star,
        .star_percent,
        .star_pipe,
        => true,
        else => false,
    };
}

fn range_has_top_level_multiplicative(context: *const Context, range: TokenRange) bool {
    const tokens = context.tokens;

    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var depth: u32 = 0;

    for (range.start..range.end) |position| {
        const token = tokens[position];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (is_zig_multiplicative_operator(token)) return true;
    }

    return false;
}

fn range_has_slice_dots(context: *const Context, range: TokenRange) bool {
    const tokens = context.tokens;

    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var depth: u32 = 0;

    for (range.start..range.end) |position| {
        const token = tokens[position];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth == 0) {
            if (token.exact_kind(ZigKind) == .dot_dot) return true;
        }
    }

    return false;
}

fn ends_with_zig_length(context: *const Context, options: struct { start: u32, stop: u32 }) bool {
    const tokens = context.tokens;

    assert(options.start < options.stop);
    assert(options.stop <= tokens.len);

    if (context.front.language != .zig) return false;
    if (options.stop - options.start < 3) return false;

    const last = options.stop - 1;
    if (tokens[last].kind != .identifier) return false;
    if (!tokens[last - 1].is_punctuation(.dot)) return false;
    if (tokens[last - 1].length != 1) return false;
    return std.mem.eql(u8, context.text(tokens[last]), member_length);
}

fn member_kind(context: *const Context, options: struct { start: u32, stop: u32 }) Operand {
    const tokens = context.tokens;

    assert(options.start < options.stop);
    assert(options.stop <= tokens.len);

    if (options.stop - options.start < 3) return .unknown;

    const last = options.stop - 1;

    const called = tokens[last].is_punctuation(.paren_close) and
        tokens[last - 1].is_punctuation(.paren_open);

    const member = if (called) last - 2 else last;
    if (member <= options.start) return .unknown;
    if (tokens[member].kind != .identifier) return .unknown;
    if (!tokens[member - 1].is_punctuation(.dot)) return .unknown;
    if (tokens[member - 1].length != 1) return .unknown;

    const name = context.text(tokens[member]);
    if (called) return if (method_is_float(context, name)) .float else .unknown;

    const file_spelled = file_member_spelled(context, .{
        .start = options.start,
        .stop = options.stop,
    });

    if (file_spelled) |start| return spelled_operand_kind(context, start);

    if (receiver_spelled(context, .{
        .start = options.start,
        .stop = options.stop,
    })) |spelled| return type_text_operand_kind(context.front.language, spelled);

    return field_operand_kind(context, name);
}

fn type_text_operand_kind(language: Language, text: []const u8) Operand {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);

    assert(trimmed.len <= text.len);

    if (trimmed.len == 0) return .unknown;
    if (names_a_float_type(trimmed)) return .float;
    return integer_type_of(language, trimmed) orelse .unknown;
}

fn receiver_spelled(
    context: *const Context,
    options: struct { start: u32, stop: u32 },
) ?[]const u8 {
    assert(options.start < options.stop);
    assert(options.stop <= context.tokens.len);

    if (expression_spanning(context, .{ .start = options.start, .stop = options.stop })) |view| {
        if (context.tables.receiver_type_of(&.{ .node = view, .receiver = view })) |spelled| {
            return spelled;
        }
    }

    if (options.stop - options.start != 3) return null;
    if (inline_field_spelled(context, options.start)) |spelled| return spelled;

    const container = self_qualified_type_of(context, options.start) orelse return null;

    return field_spelled(context, &.{
        .container = container,
        .name = context.text(context.tokens[options.start + 2]),
    });
}

fn inline_field_spelled(context: *const Context, head: u32) ?[]const u8 {
    const tokens = context.tokens;

    assert(head + 2 < tokens.len);

    const receiver = context.text(tokens[head]);
    const field = context.text(tokens[head + 2]);
    const function = context.function_at(tokens[head].offset) orelse return null;
    const held = function.as_function() orelse return null;
    var parameters = held.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return null;
        const named = parameter.name orelse continue;
        const span = parameter.type_span orelse continue;

        if (!std.mem.eql(u8, context.front_text(named), receiver)) continue;
        return struct_field_spelled(context, span, field);
    }

    return null;
}

fn struct_field_spelled(context: *const Context, span: Span, field: []const u8) ?[]const u8 {
    assert(span.end() <= context.source.len);

    const tokens = context.tokens_in(span);

    assert(field.len > 0);

    if (tokens.len < 4) return null;
    if (!tokens[0].is_keyword(.@"struct")) return null;

    var braces: u32 = 0;
    var groups: u32 = 0;

    for (tokens, 0..) |token, offset| {
        if (token.kind == .block_start) braces += 1;
        if (token.kind == .block_end) braces -|= 1;
        if (opens_a_group(token)) groups += 1;
        if (closes_a_group(token)) groups -|= 1;
        if (braces != 1) continue;
        if (groups != 0) continue;
        if (offset + 2 >= tokens.len) return null;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), field)) continue;
        if (!tokens[offset + 1].is_punctuation(.colon)) continue;
        return field_type_text(context, tokens[offset + 2 ..]);
    }

    return null;
}

fn field_type_text(context: *const Context, tokens: []const Token) ?[]const u8 {
    assert(tokens.len > 0);

    var groups: u32 = 0;
    var end = tokens[0].offset;

    for (tokens) |token| {
        if (groups == 0) {
            if (token.kind == .block_end) break;
            if (token.is_punctuation(.comma)) break;
            if (token.is_punctuation(.assign)) break;
        }

        if (token.kind == .block_start) groups += 1;
        if (token.kind == .block_end) groups -|= 1;
        if (opens_a_group(token)) groups += 1;
        if (closes_a_group(token)) groups -|= 1;

        end = token.end();
    }

    if (end == tokens[0].offset) return null;

    assert(end > tokens[0].offset);

    return scan.trim_ascii(context.source[tokens[0].offset..end]);
}

fn opens_a_group(token: Token) bool {
    if (token.is_punctuation(.paren_open)) return true;
    return token.is_punctuation(.bracket_open);
}

fn closes_a_group(token: Token) bool {
    if (token.is_punctuation(.paren_close)) return true;
    return token.is_punctuation(.bracket_close);
}

fn expression_spanning(context: *const Context, options: struct { start: u32, stop: u32 }) ?View {
    assert(options.start < options.stop);
    assert(options.stop <= context.tokens.len);

    const offset = context.tokens[options.start].offset;
    const end = context.tokens[options.stop - 1].end();
    const positions = context.front.nodes_of(.expression);
    const before: ViewBefore = .{ .context = context, .offset = offset };
    const first = std.sort.partitionPoint(u32, positions, before, ViewBefore.precedes);

    assert(first <= positions.len);

    for (positions[first..]) |position| {
        const view = context.view(position);
        const span = view.span();
        if (span.offset != offset) return null;
        if (span.end() == end) return view;
    }

    return null;
}

fn self_qualified_type_of(context: *const Context, head: u32) ?[]const u8 {
    assert(head < context.tokens.len);

    const name = context.text(context.tokens[head]);
    const function = context.function_at(context.tokens[head].offset) orelse return null;
    const range = context.range_of(function.span());
    const body = context.tokens[range.start..range.end];

    var names = context.division_names().of(context, &.{
        .name = name,
        .range = range,
        .role = .declared,
    });

    for (0..body.len) |_| {
        const named = names.next() orelse return null;
        const offset = named - range.start;
        if (offset + 5 >= body.len) return null;
        if (!body[offset + 1].is_punctuation(.colon)) continue;
        if (context.is_path_separator(body[offset + 1])) continue;
        if (body[offset + 2].kind != .identifier) continue;
        if (!body[offset + 3].is_punctuation(.dot)) continue;
        if (body[offset + 4].kind != .identifier) continue;
        if (body[offset + 5].is_punctuation(.dot)) return null;
        if (!names_the_file_itself(context, context.text(body[offset + 2]))) return null;
        return context.text(body[offset + 4]);
    }

    return null;
}

fn names_the_file_itself(context: *const Context, name: []const u8) bool {
    const tokens = context.tokens;

    assert(name.len > 0);

    var names = declared_in_file(context, name);

    for (0..tokens.len) |_| {
        const index = names.next() orelse return false;
        if (index + 3 >= tokens.len) return false;
        if (!tokens[index + 1].is_punctuation(.assign)) continue;
        if (!std.mem.eql(u8, context.text(tokens[index + 2]), self_type_builtin)) continue;
        return tokens[index + 3].is_punctuation(.paren_open);
    }

    return false;
}

fn field_spelled(
    context: *const Context,
    options: *const struct { container: []const u8, name: []const u8 },
) ?[]const u8 {
    assert(options.container.len > 0);
    assert(options.name.len > 0);

    const fields = context.tables.fields_held(&.{
        .held = options.container,
        .name = options.name,
    });

    for (fields) |*field| {
        if (!std.mem.eql(u8, context.span_text(field.container), options.container)) continue;
        if (!std.mem.eql(u8, context.span_text(field.name), options.name)) continue;
        return scan.trim_ascii(context.span_text(field.spelled));
    }

    return null;
}

fn field_operand_kind(context: *const Context, name: []const u8) Operand {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    return field_unwrapped_kind(context, name, .direct);
}

fn table_field_kind(context: *const Context, field: anytype, mode: UnwrapMode) Operand {
    assert(field.spelled.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (field.indexed) {
        if (mode == .direct) return .unknown;
    }

    const text = scan.trim_ascii(context.span_text(field.spelled));
    const parsed = type_text_unwrapped_kind(context.front.language, text, mode);
    if (parsed != .unknown) return parsed;

    if (field.indexed) {
        if (mode == .index) return type_text_operand_kind(context.front.language, text);
    }

    return .unknown;
}

fn field_unwrapped_kind(context: *const Context, name: []const u8, mode: UnwrapMode) Operand {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    var agreed = fields_kind(context, name, mode);

    if (agreed) |held| {
        if (held == .unknown) return .unknown;
    }

    if (file_field_spelled(context, name)) |start| {
        const kind = spelled_unwrapped_kind(context, start, mode);
        if (kind == .unknown) return .unknown;

        if (agreed) |held| {
            if (held != kind) return .unknown;
        } else {
            agreed = kind;
        }
    }

    const found = agreed orelse return .unknown;
    if (found == .float) return .float;
    if (context.front.language != .zig) return .unknown;
    return found;
}

fn fields_kind(context: *const Context, name: []const u8, mode: UnwrapMode) ?Operand {
    assert(name.len > 0);

    const fields = context.tables.fields_named(name);
    const rows = context.tables.fields.const_slice();

    assert(fields.len <= rows.len);

    const first = for (fields, 0..) |*field, offset| {
        if (std.mem.eql(u8, context.span_text(field.name), name)) break offset;
    } else return null;

    const row = fields.ptr - rows.ptr + first;
    const held = context.division_names().field_kinds[row].getPtr(mode);
    if (held.*) |kind| return kind;

    var agreed: ?Operand = null;

    for (fields[first..]) |*field| {
        if (!std.mem.eql(u8, context.span_text(field.name), name)) continue;

        const kind = table_field_kind(context, field, mode);
        const differs = agreed != null and agreed.? != kind;

        agreed = if (differs) .unknown else kind;

        if (agreed.? == .unknown) break;
    }

    held.* = agreed;

    return agreed;
}

fn member_unwrapped_kind(context: *const Context, range: TokenRange, mode: UnwrapMode) Operand {
    const tokens = context.tokens;

    assert(range.start < range.end);
    assert(range.end <= tokens.len);

    if (range.end - range.start < 3) return .unknown;

    const last = range.end - 1;
    if (tokens[last].kind != .identifier) return .unknown;
    if (!tokens[last - 1].is_punctuation(.dot)) return .unknown;
    if (tokens[last - 1].length != 1) return .unknown;

    const file_spelled = file_member_spelled(context, .{
        .start = range.start,
        .stop = range.end,
    });

    if (file_spelled) |start| return spelled_unwrapped_kind(context, start, mode);

    if (range.end - range.start == 3) {
        if (inline_field_spelled(context, range.start)) |spelled| {
            return type_text_unwrapped_kind(context.front.language, spelled, mode);
        }

        if (self_qualified_type_of(context, range.start)) |container| {
            const member = context.text(tokens[last]);
            const fields = context.tables.fields_held(&.{ .held = container, .name = member });

            for (fields) |*field| {
                if (!std.mem.eql(u8, context.span_text(field.container), container)) continue;
                if (!std.mem.eql(u8, context.span_text(field.name), member)) continue;

                const resolved = table_field_kind(context, field, mode);
                if (resolved != .unknown) return resolved;
            }
        }
    }

    if (receiver_spelled(context, .{
        .start = range.start,
        .stop = range.end,
    })) |spelled| {
        const resolved = type_text_unwrapped_kind(context.front.language, spelled, mode);
        if (resolved != .unknown) return resolved;
    }

    return field_unwrapped_kind(context, context.text(tokens[last]), mode);
}

fn type_text_unwrapped_kind(language: Language, text: []const u8, mode: UnwrapMode) Operand {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);

    assert(trimmed.len <= text.len);

    if (trimmed.len == 0) return .unknown;

    return switch (mode) {
        .direct => type_text_operand_kind(language, trimmed),
        .deref => blk: {
            if (trimmed[0] != '*') break :blk .unknown;

            const rest = strip_type_text_qualifiers(trimmed[1..]);

            break :blk type_text_operand_kind(language, rest);
        },
        .index => blk: {
            var rest = trimmed;

            if (rest[0] == '*') {
                rest = strip_type_text_qualifiers(rest[1..]);
                if (rest.len == 0) break :blk .unknown;
            }

            if (rest[0] != '[') break :blk .unknown;

            const close = matching_bracket_byte(rest) orelse break :blk .unknown;
            const element = strip_type_text_qualifiers(rest[close + 1 ..]);

            break :blk type_text_operand_kind(language, element);
        },
        .optional => blk: {
            if (trimmed[0] == '?') break :blk type_text_operand_kind(language, trimmed[1..]);

            const bang = std.mem.findScalar(u8, trimmed, '!') orelse break :blk .unknown;

            break :blk type_text_operand_kind(language, trimmed[bang + 1 ..]);
        },
    };
}

fn strip_type_text_qualifiers(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = scan.trim_ascii(text);

    for (0..spelling_step_max) |_| {
        if (rest.len == 0) return rest;

        if (strip_word_prefix(&.{ .text = rest, .word = "const" })) |after| {
            rest = after;

            continue;
        }

        if (strip_word_prefix(&.{ .text = rest, .word = "volatile" })) |after| {
            rest = after;

            continue;
        }

        if (strip_word_prefix(&.{ .text = rest, .word = "allowzero" })) |after| {
            rest = after;

            continue;
        }

        if (strip_paren_qualifier(&.{ .text = rest, .word = "align" })) |after| {
            rest = after;

            continue;
        }

        if (strip_paren_qualifier(&.{ .text = rest, .word = "addrspace" })) |after| {
            rest = after;

            continue;
        }

        return rest;
    }

    assert(rest.len <= text.len);

    return rest;
}

fn strip_word_prefix(options: *const struct { text: []const u8, word: []const u8 }) ?[]const u8 {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.text, options.word)) return null;
    if (options.text.len <= options.word.len) return null;
    if (!scan.is_ascii_whitespace(options.text[options.word.len])) return null;
    return scan.trim_ascii(options.text[options.word.len..]);
}

fn strip_paren_qualifier(
    options: *const struct { text: []const u8, word: []const u8 },
) ?[]const u8 {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.text, options.word)) return null;

    const after_word = scan.trim_ascii(options.text[options.word.len..]);
    if (after_word.len == 0) return null;
    if (after_word[0] != '(') return null;

    var depth: u32 = 0;

    for (after_word, 0..) |byte, offset| {
        if (byte == '(') depth += 1;

        if (byte == ')') {
            depth -|= 1;

            if (depth == 0) return scan.trim_ascii(after_word[offset + 1 ..]);
        }
    }

    return null;
}

fn matching_bracket_byte(text: []const u8) ?usize {
    assert(text.len > 0);
    assert(text[0] == '[');

    var depth: u32 = 0;

    for (text, 0..) |byte, offset| {
        if (byte == '[') depth += 1;

        if (byte == ']') {
            depth -|= 1;

            if (depth == 0) return offset;
        }
    }

    return null;
}

fn field_is_float(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    return field_operand_kind(context, name) == .float;
}

fn method_is_float(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    var floats: u32 = 0;

    for (context.tables.rows_named(name)) |row| {
        const function = &context.tables.functions()[row];
        if (!std.mem.eql(u8, context.span_text(function.name), name)) continue;

        const held = context.view(function.node).as_function() orelse return false;
        const span = support.returns_span(context, held) orelse return false;
        if (!return_span_is_float(context, span)) return false;

        floats += 1;
    }

    return floats > 0;
}

fn return_span_is_float(context: *const Context, span: Span) bool {
    assert(span.end() <= context.source.len);
    assert(span.length <= context.source.len);

    if (context.front.language != .zig) return names_a_float_type(context.span_text(span));

    const start = context.lexer_index_from(span.offset);
    if (start >= context.tokens.len) return false;
    return spelled_is_float(context, start);
}

fn is_float_token(token: Token, text: []const u8) bool {
    assert(text.len == token.length);

    const float = switch (token.kind) {
        .number => number_is_float(text),
        .identifier => names_a_float_type(text) or names_a_float_conversion(text) or
            scan.word_in(&float_builtins, text),
        else => false,
    };

    if (float) assert(text.len > 0);

    return float;
}

fn names_a_float_conversion(text: []const u8) bool {
    assert(text.len > 0);

    for (float_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return true;
    }

    return false;
}

fn is_integer_token(
    context: *const Context,
    token: Token,
    options: struct { offset: u32, start: u32 },
) bool {
    assert(token.end() <= context.source.len);
    assert(options.start <= options.offset);
    assert(options.offset < context.tokens.len);

    const text = context.text(token);

    switch (token.kind) {
        .number => {
            if (number_is_float(text)) return false;
            if (options.offset == options.start) return true;
            return !names_a_tuple_field(context, options.offset);
        },
        .identifier => {
            if (context.front.language == .odin) {
                return is_odin_integer_evidence(context, .{
                    .offset = options.offset,
                    .start = options.start,
                });
            }

            if (integer_type_of(context.front.language, text) != null) return true;

            return measures_a_length(context, .{
                .offset = options.offset,
                .start = options.start,
            });
        },
        else => return false,
    }
}

fn is_odin_integer_evidence(
    context: *const Context,
    options: struct { offset: u32, start: u32 },
) bool {
    const tokens = context.tokens;

    assert(context.front.language == .odin);
    assert(options.offset < tokens.len);

    const text = context.text(tokens[options.offset]);

    if (options.offset >= 2) {
        const casts = tokens[options.offset - 1].is_punctuation(.paren_open) and
            is_odin_cast_keyword(context, tokens[options.offset - 2]);

        if (casts) {
            return integer_type_of(.odin, text) != null;
        }
    }

    if (options.offset + 1 >= tokens.len) return false;
    if (!tokens[options.offset + 1].is_punctuation(.paren_open)) return false;

    if (options.offset > options.start) {
        if (tokens[options.offset - 1].is_punctuation(.dot)) return false;
    }

    if (std.mem.eql(u8, text, member_length)) return true;
    if (std.mem.eql(u8, text, cap_word)) return true;
    return integer_type_of(.odin, text) != null;
}

fn is_odin_cast_keyword(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .odin) return false;
    if (token.kind != .keyword) return false;
    return scan.word_in(&odin_cast_words, context.text(token));
}

fn names_a_tuple_field(context: *const Context, offset: u32) bool {
    assert(offset > 0);
    assert(offset < context.tokens.len);

    const before = context.tokens[offset - 1];
    if (!before.is_punctuation(.dot)) return false;
    return before.length == 1;
}

fn opens_an_index_or_arguments(
    context: *const Context,
    options: struct { offset: u32, start: u32 },
) bool {
    assert(options.start <= options.offset);
    assert(options.offset < context.tokens.len);

    if (options.offset == options.start) return false;

    const token = context.tokens[options.offset];
    const before = context.tokens[options.offset - 1];

    const follows_a_value = before.kind == .identifier or
        before.is_punctuation(.paren_close) or
        before.is_punctuation(.bracket_close);

    if (token.is_punctuation(.bracket_open)) return follows_a_value;
    if (!token.is_punctuation(.paren_open)) return false;
    if (follows_a_value) return true;
    return before.is_punctuation(.greater) or before.is_punctuation(.bang);
}

fn casts_to_a_float(context: *const Context, end: u32) bool {
    assert(end <= context.tokens.len);

    if (end + 1 >= context.tokens.len) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[end]), cast_word)) return false;
    return names_a_float_type(context.text(context.tokens[end + 1]));
}

fn measures_a_length(context: *const Context, options: struct { offset: u32, start: u32 }) bool {
    assert(options.start <= options.offset);
    assert(options.offset < context.tokens.len);

    if (options.offset == options.start) return false;
    if (!context.tokens[options.offset - 1].is_punctuation(.dot)) return false;

    const text = context.text(context.tokens[options.offset]);
    if (std.mem.eql(u8, text, member_length)) return true;
    if (!std.mem.eql(u8, text, member_count)) return false;
    if (options.offset + 1 >= context.tokens.len) return false;
    return context.tokens[options.offset + 1].is_punctuation(.paren_open);
}

fn declared_kind(context: *const Context, index: u32) Operand {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    if (context.front.language == .odin) return odin_declared_kind(context, index);
    if (context.front.language == .zig) return zig_declared_kind(context, index);

    const name = context.text(context.tokens[index]);
    const function = context.function_at(context.tokens[index].offset) orelse return .unknown;
    const range = context.range_of(function.span());
    const body = context.tokens[range.start..range.end];

    var names = context.division_names().of(context, &.{
        .name = name,
        .range = range,
        .role = .declared,
    });

    for (0..body.len) |_| {
        const named = names.next() orelse break;
        const offset = named - range.start;
        const type_offset = declared_type_offset(context, body, offset) orelse continue;
        const spelled = context.text(body[type_offset]);
        if (names_a_float_type(spelled)) return .float;

        const kind = integer_type_of(context.front.language, spelled) orelse continue;
        if (kind != .signed) return kind;

        const after: TokenRange = .{
            .end = @max(index, range.start + @as(u32, @intCast(type_offset)) + 1),
            .start = range.start + @as(u32, @intCast(type_offset)) + 1,
        };

        if (rebinding_in(context, name, after) != null) return .unknown;
        return kind;
    }

    return cast_kind(context, .{ .end = @max(index, range.start), .start = range.start }, index);
}

fn declared_type_offset(context: *const Context, body: []const Token, offset: usize) ?usize {
    assert(offset < body.len);
    assert(body[offset].kind == .identifier);

    const cursor = offset + 1;

    if (cursor + 1 >= body.len) return null;
    if (!body[cursor].is_punctuation(.colon)) return null;
    if (context.is_path_separator(body[cursor])) return null;
    if (body[cursor + 1].kind != .identifier) return null;
    assert(cursor > offset);

    return cursor + 1;
}

fn odin_declared_kind(context: *const Context, index: u32) Operand {
    assert(index < context.tokens.len);
    assert(context.front.language == .odin);

    const bindings = context.front.bindings();
    var name = context.tokens[index].span();

    for (0..odin_copy_count_max) |_| {
        const reference = bindings.reference_bound_named(name) orelse return .unknown;
        const binding = bindings.reference_at(reference).resolution.bound;

        if (odin_types.declared_type(context, binding)) |spelled| {
            return odin_spelled_kind(context, spelled);
        }

        const value = odin_types.initializer_of(context, binding) orelse return .unknown;

        switch (value.kind()) {
            .call_expression => {
                const callee = value.child_first() orelse return .unknown;

                return odin_spelled_kind(context, callee);
            },
            .cast_expression => {
                const spelled = value.child_first_of(.type) orelse return .unknown;

                return odin_spelled_kind(context, spelled);
            },
            .identifier_node => name = value.span(),
            else => return .unknown,
        }
    }

    return .unknown;
}

fn odin_spelled_kind(context: *const Context, spelled: OdinView) Operand {
    assert(context.front.language == .odin);
    assert(spelled.span().end() <= context.source.len);

    const name = odin_types.primitive_name(context, spelled) orelse return .unknown;
    if (names_a_float_type(name)) return .float;
    if (std.mem.eql(u8, name, member_length)) return .signed;
    if (std.mem.eql(u8, name, cap_word)) return .signed;
    return integer_type_of(.odin, name) orelse .unknown;
}

fn zig_declared_kind(context: *const Context, index: u32) Operand {
    assert(index < context.tokens.len);
    assert(context.front.language == .zig);

    const declared = declaration_of(context, index) orelse return .unknown;
    if (declared.known) |kind| return kind;
    if (declared.spelled) |start| return spelled_operand_kind(context, start);
    return .unknown;
}

fn cast_kind(context: *const Context, before: TokenRange, index: u32) Operand {
    assert(index < context.tokens.len);
    assert(before.start <= before.end);

    const name = context.text(context.tokens[index]);
    const named = rebinding_in(context, name, before) orelse return .unknown;

    return cast_closing(context, context.tokens[named..before.end]);
}

fn cast_closing(context: *const Context, binding: []const Token) Operand {
    assert(binding.len > 0);
    assert(binding[0].kind == .identifier);

    var depth: u32 = 0;

    for (binding, 0..) |token, position| {
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            if (token.is_punctuation(.semicolon)) {
                if (position < 2) return .unknown;
                if (!std.mem.eql(u8, context.text(binding[position - 2]), cast_word)) {
                    return .unknown;
                }

                return integer_type_of(
                    context.front.language,
                    context.text(binding[position - 1]),
                ) orelse .unknown;
            }
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return .unknown;
}

fn rebinding_in(context: *const Context, name: []const u8, range: TokenRange) ?u32 {
    assert(name.len > 0);
    assert(range.start <= range.end);

    var names = context.division_names().of(context, &.{
        .name = name,
        .range = range,
        .role = .declared,
    });

    for (range.start..range.end) |_| {
        const named = names.next_last() orelse return null;
        const declare = declare_before(context, named) orelse continue;
        if (declare < range.start) return null;
        if (binding_holds_at(context, .{ .declare = declare, .use = range.end })) return named;
    }

    return null;
}

fn declare_before(context: *const Context, named: u32) ?u32 {
    const tokens = context.tokens;

    assert(named < tokens.len);
    assert(tokens[named].kind == .identifier);

    if (named == 0) return null;

    const distance: u32 = if (tokens[named - 1].is_keyword(.mutable)) 2 else 1;
    if (named < distance) return null;

    const declare = named - distance;

    assert(declare < named);

    return if (tokens[declare].is_keyword(.declare)) declare else null;
}

fn binding_holds_at(context: *const Context, options: struct { declare: u32, use: u32 }) bool {
    const tokens = context.tokens;

    assert(options.declare < options.use);
    assert(options.use <= tokens.len);

    if (context.pairs.enclosing_at(tokens[options.declare].offset)) |around| {
        const close = context.pairs.partner_of(around.open) orelse options.use;
        if (close < options.use) return false;
    }

    var cursor = options.declare;

    for (options.declare..options.use) |_| {
        if (cursor >= options.use) return false;

        const token = tokens[cursor];
        if (token.is_punctuation(.semicolon)) return true;
        if (token.closes_a_group_or_block()) return false;

        const last = if (token.opens_a_group_or_block())
            context.pairs.partner_of(cursor) orelse return false
        else
            cursor;

        assert(last >= cursor);

        cursor = last + 1;
    }

    return false;
}

fn number_is_float(text: []const u8) bool {
    assert(text.len > 0);

    if (text.len >= 2) {
        if (text[0] == '0') {
            if (std.ascii.toLower(text[1]) == 'x') {
                return std.mem.findAny(u8, text[2..], ".pP") != null;
            }

            for (radix_prefixes) |prefix| {
                if (std.ascii.toLower(text[1]) == prefix[1]) return false;
            }
        }
    }

    if (std.mem.findAny(u8, text, ".eE") != null) return true;

    const suffixed = std.mem.endsWith(u8, text, "f32") or std.mem.endsWith(u8, text, "f64");

    if (suffixed) assert(text.len >= 3);

    return suffixed;
}

fn names_a_float_type(text: []const u8) bool {
    if (scan.word_in(&float_type_words, text)) return true;
    if (text.len < 3) return false;
    if (text[0] != 'f') return false;

    const digits = endian_stripped(text[1..]);

    assert(text[0] == 'f');

    if (digits.len < 2) return false;

    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

fn endian_stripped(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len >= 4) {
        if (std.mem.endsWith(u8, text, "le")) return text[0 .. text.len - 2];
        if (std.mem.endsWith(u8, text, "be")) return text[0 .. text.len - 2];
    }

    return text;
}

fn integer_type_of(language: Language, text: []const u8) ?Operand {
    if (text.len == 0) return null;

    if (language == .odin) {
        if (scan.word_in(&odin_signed_types, text)) return .signed;
        if (scan.word_in(&odin_unsigned_types, text)) return .unsigned;
    }

    const kind: Operand = switch (text[0]) {
        'i' => .signed,
        'u' => .unsigned,
        else => return null,
    };

    const rest = text[1..];

    assert(rest.len + 1 == text.len);

    if (std.mem.eql(u8, rest, "size")) return kind;

    const digits = if (language == .odin) endian_stripped(rest) else rest;
    if (digits.len == 0) return null;

    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }

    return kind;
}

fn operand_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    if (context.front.language == .zig) {
        if (is_binary_division_or_remainder(context.tokens[index])) {
            return zig_multiplicative_start(context, index, true);
        }
    }

    return factor_start(context, index, true);
}

fn division_span(
    context: *const Context,
    options: struct { first: u32, index: u32, last: u32 },
) Span {
    assert(options.first <= options.index);
    assert(options.index < options.last);

    if (division_of(context, options.index)) |division| return division.span();

    const start = if (context.front.language == .rust)
        rust_dividend_start(context, options.index)
    else
        anchor_start(context, options.first);

    return stream.span_of_range(context.tokens, .{ .start = start, .until = options.last });
}

fn division_of(context: *const Context, index: u32) ?View {
    assert(index < context.tokens.len);

    switch (context.front.language) {
        .odin, .rust => {},
        else => return null,
    }

    const operator = context.tokens[index];
    const after = context.significant_after(index) orelse return null;
    const divisor = node_starting_at(context, context.tokens[after].offset) orelse return null;
    const division = divisor.parent() orelse return null;

    const divides = switch (division) {
        .odin => |held| switch (held.kind()) {
            .binary_expression, .update_statement => true,
            else => false,
        },
        .rust => |held| held.kind() == .expr_binary,
        else => false,
    };

    if (!divides) return null;

    const dividend = division.child_first() orelse return null;
    if (dividend.index() == divisor.index()) return null;
    if (dividend.span().end() > operator.offset) return null;
    return division;
}

fn node_starting_at(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    const count = context.front.node_count();
    var first: u32 = 0;
    var remaining = count;

    for (0..@bitSizeOf(u32) + 1) |_| {
        if (remaining == 0) break;

        const half = remaining >> 1;
        const middle = first + half;

        if (context.view(middle).span().offset < offset) {
            first = middle + 1;
            remaining -= half + 1;
        } else {
            remaining = half;
        }
    }

    assert(remaining == 0);

    if (first == count) return null;

    const found = context.view(first);
    if (found.span().offset != offset) return null;
    return found;
}

fn rust_dividend_start(context: *const Context, operator: u32) u32 {
    assert(context.front.language == .rust);
    assert(operator < context.tokens.len);

    var start = operator;
    var stop = operator;

    for (0..spelling_step_max) |_| {
        const factor = anchor_start(context, rust_factor_start(context, stop));
        if (factor == stop) break;

        start = factor;
        stop = context.significant_before(factor) orelse break;

        if (!scan.word_in(&rust_dividend_words, context.text(context.tokens[stop]))) break;
    }

    assert(start <= operator);

    return start;
}

fn rust_factor_start(context: *const Context, stop: u32) u32 {
    assert(context.front.language == .rust);
    assert(stop < context.tokens.len);

    var cursor = stop;

    for (0..spelling_step_max) |_| {
        cursor = factor_start(context, cursor, true);

        const before = context.significant_before(cursor) orelse break;

        if (scan.word_in(&rust_postfix_words, context.text(context.tokens[before]))) {
            cursor = before;

            continue;
        }

        cursor = rust_paths.turbofish_start(context, before) orelse break;
    }

    assert(cursor <= stop);

    return cursor;
}

fn anchor_start(context: *const Context, first: u32) u32 {
    assert(first < context.tokens.len);

    var cursor = first;

    for (0..spelling_step_max) |_| {
        const previous = context.significant_before(cursor) orelse break;
        if (!is_unary_prefix(context, previous)) break;

        if (context.significant_before(previous)) |before| {
            if (precedes_binary_operator(context, before)) break;
        }

        cursor = previous;
    }

    assert(cursor <= first);

    return cursor;
}

fn is_unary_prefix(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const language = context.front.language;

    if (token.is_punctuation(.bang)) return language == .rust or language == .odin;
    if (token.is_punctuation(.star)) return language == .rust;

    if (language == .rust) {
        if (borrows(context, index)) return true;
    }

    if (!token.is_punctuation(.other)) return false;

    const text = context.text(token);
    if (std.mem.eql(u8, text, minus_word)) return true;

    if (language == .zig) {
        if (scan.word_in(&negation_words, text)) return true;
    }

    const spelled_by_builtin = language == .zig or language == .odin;

    if (spelled_by_builtin) {
        if (std.mem.eql(u8, text, tilde_word)) return true;
    }

    return language == .odin and std.mem.eql(u8, text, plus_word);
}

fn borrows(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.front.language == .rust);

    const text = context.text(context.tokens[index]);
    if (std.mem.eql(u8, text, borrow_word)) return true;
    if (!std.mem.eql(u8, text, mutable_word)) return false;

    const before = context.significant_before(index) orelse return false;
    return std.mem.eql(u8, context.text(context.tokens[before]), borrow_word);
}

fn precedes_binary_operator(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind == .number) return true;
    if (token.kind == .string) return true;
    if (closes_a_condition(context, index)) return false;

    const candidate = context.front.language == .zig and token.kind == .identifier and index > 0;

    if (candidate) {
        const colon = context.tokens[index - 1];

        if (colon.is_punctuation(.colon)) {
            if (colon.length == 1) return false;
        }
    }

    return ends_a_value(context, index);
}

fn is_binary_division_or_remainder(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(Token.is_significant(token.kind));

    if (token.is_punctuation(.slash)) return true;
    return token.exact_kind(ZigKind) == .percent;
}

fn is_zig_multiplicative_operator(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(Token.is_significant(token.kind));

    if (token.is_punctuation(.slash)) return true;

    const exact = token.exact_kind(ZigKind) orelse return false;

    return switch (exact) {
        .percent, .star, .star_percent, .star_pipe => true,
        else => false,
    };
}

fn zig_multiplicative_start(context: *const Context, index: u32, allow_postfix: bool) u32 {
    assert(index < context.tokens.len);
    assert(context.front.language == .zig);

    const last = context.significant_before(index) orelse return index;
    var cursor = factor_start(context, last + 1, allow_postfix);
    if (cursor > last) return index;

    for (0..index + 1) |_| {
        const before = context.significant_before(cursor) orelse break;

        const operator = if (negates_a_value(context, context.tokens[before]))
            context.significant_before(before) orelse break
        else
            before;

        if (!is_zig_multiplicative_operator(context.tokens[operator])) break;

        const factor_last = context.significant_before(operator) orelse break;
        const factor_first = factor_start(context, factor_last + 1, allow_postfix);
        if (factor_first > factor_last) break;

        cursor = factor_first;
    }

    assert(cursor <= index);

    return cursor;
}

fn factor_start(context: *const Context, index: u32, allow_postfix: bool) u32 {
    assert(index <= context.tokens.len);

    var cursor = index;

    for (0..index + 1) |_| {
        if (cursor == 0) break;

        const before = cursor - 1;
        const token = context.tokens[before];

        if (cursor < index) {
            if (!precedes_operand_token(context, .{ .before = before, .current = cursor })) break;
        }

        if (token.closes_a_group()) {
            if (closes_a_condition(context, before)) break;

            cursor = context.pairs.open_of(before) orelse before;

            continue;
        }

        const part = if (allow_postfix)
            is_value_part(context, before)
        else
            is_operand_part(context, token);

        if (!part) break;

        cursor = before;
    }

    assert(cursor <= index);

    return cursor;
}

fn precedes_operand_token(
    context: *const Context,
    options: struct { before: u32, current: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.before < options.current);
    assert(options.current < tokens.len);

    const current = tokens[options.current];

    if (current.opens_a_group()) return true;
    if (current.is_punctuation(.dot)) return true;
    if (context.is_path_separator(current)) return true;
    if (is_postfix(context, options.current)) return true;
    if (odin_cast_close(context, options.before)) return true;

    const before = tokens[options.before];
    if (before.is_punctuation(.dot)) return before.length == 1;
    return context.is_path_separator(before);
}

fn odin_cast_close(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .odin) return false;
    if (!context.tokens[index].is_punctuation(.paren_close)) return false;

    const open = context.pairs.open_of(index) orelse return false;
    if (open == 0) return false;
    return is_odin_cast_keyword(context, context.tokens[open - 1]);
}

fn closes_a_condition(context: *const Context, close: u32) bool {
    const tokens = context.tokens;

    assert(close < tokens.len);

    if (!tokens[close].is_punctuation(.paren_close)) return false;

    const open = context.pairs.open_of(close) orelse return false;
    const head = context.significant_before(open) orelse return false;

    assert(head < open);

    return heads_a_condition(context, tokens[head]);
}

fn operand_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    const count: u32 = @intCast(context.tokens.len);
    var cursor = start;

    for (0..count + 1) |_| {
        if (cursor >= count) break;

        const token = context.tokens[cursor];

        if (token.opens_a_group()) {
            const range = context.pairs.arguments_of(cursor) orelse break;

            cursor = range.last + 1;

            continue;
        }

        if (!is_operand_part(context, token)) break;

        cursor += 1;
    }

    const end = @min(@max(cursor, start + 1), count);

    assert(end <= count);

    return end;
}

fn is_operand_part(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const part = switch (token.kind) {
        .identifier, .number, .string => true,
        .keyword => is_odin_cast_keyword(context, token),
        .punctuation => |punctuation| switch (punctuation) {
            .colon => context.is_path_separator(token),
            .dot => token.length == 1 and context.text(token)[0] == dot_mark,
            else => false,
        },
        .block_end, .block_start, .comment, .newline => false,
    };

    if (part) assert(token.kind != .newline);
    if (part) assert(token.kind != .comment);

    return part;
}

fn is_shift(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(token.length <= context.source.len);

    if (token.kind != .number) return false;

    const value = integer_literal_value(context.text(token)) orelse return false;
    if (value == 0) return false;
    return (value & (value - 1)) == 0;
}

fn integer_literal_value(text: []const u8) ?u128 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var base: u8 = 10;
    var digits = text;

    if (digits.len >= 2) {
        if (digits[0] == '0') {
            switch (digits[1]) {
                'b', 'B' => {
                    base = 2;
                    digits = digits[2..];
                },
                'o', 'O' => {
                    base = 8;
                    digits = digits[2..];
                },
                'x', 'X' => {
                    base = 16;
                    digits = digits[2..];
                },
                else => {},
            }
        }
    }

    if (digits.len == 0) return null;

    var value: u128 = 0;
    var saw_digit = false;

    for (digits) |byte| {
        if (byte == '_') continue;

        const digit = std.fmt.charToDigit(byte, base) catch |err| switch (err) {
            error.InvalidCharacter => return null,
        };

        value = std.math.mul(u128, value, base) catch |err| switch (err) {
            error.Overflow => return null,
        };

        value = std.math.add(u128, value, digit) catch |err| switch (err) {
            error.Overflow => return null,
        };

        saw_digit = true;
    }

    if (!saw_digit) return null;
    return value;
}

fn reads_a_float(context: *const Context, operator: u32) bool {
    assert(operator < context.tokens.len);

    if (!context.conventions.division_assumes_integers) return false;
    if (encloses_a_float_builtin(context, operator)) return true;

    const start = value_start(context, operator);
    const end = value_end(context, operator + 1);

    assert(start <= operator);
    assert(end > operator);

    if (range_reads_a_float(context, .{ .end = operator, .start = start })) return true;
    return range_reads_a_float(context, .{ .end = end, .start = operator + 1 });
}

fn encloses_a_float_builtin(context: *const Context, operator: u32) bool {
    const tokens = context.tokens;

    assert(operator < tokens.len);
    assert(context.conventions.division_assumes_integers);

    if (context.front.language != .zig) return false;
    if (!tokens[operator].is_punctuation(.slash)) return false;

    var probe = operator;

    for (0..spelling_step_max) |_| {
        const enclosing = context.pairs.enclosing_at(tokens[probe].offset) orelse return false;

        assert(enclosing.open < probe);

        if (!tokens[enclosing.open].is_punctuation(.paren_open)) return false;

        const before = context.significant_before(enclosing.open) orelse return false;
        const head = tokens[before];

        if (head.kind == .identifier) {
            return takes_a_float_argument(context.text(head), enclosing.commas);
        }

        if (heads_a_condition(context, head)) return false;
        if (enclosing.commas != 0) return false;

        if (ends_a_value(context, before)) {
            if (!closes_a_condition(context, before)) return false;
        }

        probe = enclosing.open;
    }

    return false;
}

fn takes_a_float_argument(name: []const u8, commas: u32) bool {
    assert(name.len > 0);
    assert(commas < std.math.maxInt(u32));

    if (std.mem.eql(u8, name, mul_add_builtin)) return commas >= 1;
    if (commas != 0) return false;
    if (scan.word_in(&float_builtins, name)) return true;
    return scan.word_in(&float_argument_builtins, name);
}

fn value_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    if (context.front.language == .zig) {
        if (is_binary_division_or_remainder(context.tokens[index])) {
            return zig_multiplicative_start(context, index, true);
        }
    }

    return factor_start(context, index, true);
}

fn value_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    const count: u32 = @intCast(context.tokens.len);
    var cursor = start;

    for (0..count + 1) |_| {
        if (cursor >= count) break;
        if (!negates_a_value(context, context.tokens[cursor])) break;

        cursor += 1;
    }

    for (0..count + 1) |_| {
        if (cursor >= count) break;

        if (context.tokens[cursor].opens_a_group()) {
            cursor = group_after(context, cursor);

            continue;
        }

        if (!is_value_part(context, cursor)) break;

        cursor += 1;
    }

    assert(cursor >= start);
    assert(cursor <= count);

    return cursor;
}

fn negates_a_value(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (!token.is_punctuation(.other)) return false;
    return scan.word_in(&negation_words, context.text(token));
}

fn is_value_part(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (is_operand_part(context, context.tokens[index])) return true;
    return is_postfix(context, index);
}

fn is_postfix(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    if (context.front.language == .odin) {
        return token.is_punctuation(.other) and std.mem.eql(u8, text, odin_deref_word);
    }

    if (token.is_punctuation(.dot)) return std.mem.eql(u8, text, deref_word);
    if (!token.is_punctuation(.other)) return false;
    if (!std.mem.eql(u8, text, unwrap_word)) return false;
    if (index == 0) return false;
    return context.tokens[index - 1].is_punctuation(.dot);
}

fn range_reads_a_float(context: *const Context, operand: TokenRange) bool {
    assert(operand.start <= operand.end);
    assert(operand.end <= context.tokens.len);

    var reading: Reading = .{ .count = 0, .pending = @splat(.{ .end = 0, .start = 0 }) };

    reading.push(operand);

    for (0..reading_step_max) |_| {
        const range = reading.pop() orelse return false;
        if (range_floats(context, range, &reading)) return true;
    }

    return false;
}

fn range_floats(context: *const Context, range: TokenRange, reading: *Reading) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var resume_at = range.start;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        if (index < resume_at) continue;

        const token = context.tokens[index];

        if (token.opens_a_group()) {
            if (skips_the_group(context, index)) resume_at = group_after(context, index);

            continue;
        }

        const floats = switch (token.kind) {
            .identifier => name_floats(context, index, reading),
            .number => number_is_float(context.text(token)),
            else => false,
        };

        if (floats) return true;
    }

    return false;
}

fn skips_the_group(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].opens_a_group());

    const before = context.significant_before(open) orelse return false;
    const token = context.tokens[before];
    if (heads_a_condition(context, token)) return true;
    if (!ends_a_value(context, before)) return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return true;
    if (token.kind != .identifier) return true;
    return !scan.word_in(&value_builtins, context.text(token));
}

fn heads_a_condition(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    return switch (token.kind) {
        .keyword => |keyword| switch (keyword) {
            .branch, .loop, .loop_unbounded, .match => true,
            else => false,
        },
        else => false,
    };
}

fn ends_a_value(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind == .identifier) return true;
    if (token.closes_a_group()) return true;
    return is_postfix(context, index);
}

fn group_after(context: *const Context, open: u32) u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].opens_a_group());

    const close = context.pairs.partner_of(open) orelse open;

    assert(close >= open);

    return close + 1;
}

fn name_floats(context: *const Context, index: u32, reading: *Reading) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const token = context.tokens[index];
    const text = context.text(token);
    if (is_float_token(token, text)) return true;

    const calls = calls_at(context, index);

    if (is_member(context, index)) {
        if (calls) return call_returns_float(context, index);
        if (continues_a_chain(context, index)) return false;
        if (names_a_math_constant(context, index)) return true;
        return member_at_is_float(context, index);
    }

    if (continues_a_chain(context, index)) return false;
    if (calls) return call_returns_float(context, index);

    const declared = declaration_of(context, index);

    if (declared) |held| {
        if (held.known) |kind| return kind == .float;
        if (held.spelled) |start| return spelled_is_float(context, start);
        if (meets_a_float(context, index)) return true;
        if (held.initializer) |range| reading.push(range);

        return false;
    }

    return meets_a_float(context, index);
}

fn member_at_is_float(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(is_member(context, index));

    const start = factor_start(context, index + 1, false);

    if (index + 1 - start >= 3) {
        return member_kind(context, .{ .start = start, .stop = index + 1 }) == .float;
    }

    return field_is_float(context, context.text(context.tokens[index]));
}

fn call_returns_float(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(calls_at(context, index));

    const token = tokens[index];
    if (token.exact_kind(ZigKind) == .builtin) return false;

    const open = index + 1;
    const close = context.pairs.partner_of(open) orelse return false;

    assert(close > open);

    if (call_continues_chain(context, close)) return false;

    if (math_call_returns_float(context, .{ .close = close, .index = index, .open = open })) {
        return true;
    }

    const name = context.text(token);
    var matched: u32 = 0;

    for (context.tables.rows_named(name)) |row| {
        const function = &context.tables.functions()[row];
        if (!std.mem.eql(u8, context.span_text(function.name), name)) continue;

        matched += 1;

        const held = context.view(function.node).as_function() orelse return false;
        const span = support.returns_span(context, held) orelse return false;
        if (return_span_is_float(context, span)) continue;

        const generic = generic_return_is_float(context, held, span, .{
            .call = index,
            .close = close,
            .open = open,
        });

        if (!generic) return false;
    }

    if (matched > 0) return true;
    if (scan.word_in(&float_metadata_calls, name)) return false;
    return call_passes_float_type(context, .{ .close = close, .open = open });
}

fn call_continues_chain(context: *const Context, close: u32) bool {
    const tokens = context.tokens;

    assert(close < tokens.len);
    assert(tokens[close].is_punctuation(.paren_close));

    var cursor = close;

    for (0..spelling_step_max) |_| {
        const next = context.significant_after(cursor) orelse return false;

        if (tokens[next].is_punctuation(.paren_close)) {
            cursor = next;

            continue;
        }

        if (!tokens[next].is_punctuation(.dot)) return false;
        if (tokens[next].length != 1) return false;

        const member = context.significant_after(next) orelse return false;
        return tokens[member].kind == .identifier;
    }

    return false;
}

fn math_call_returns_float(
    context: *const Context,
    options: struct { close: u32, index: u32, open: u32 },
) bool {
    assert(options.index < context.tokens.len);
    assert(options.open < options.close);

    if (!is_math_call(context, options.index)) return false;

    const name = context.text(context.tokens[options.index]);
    if (scan.word_in(&float_metadata_calls, name)) return false;
    return call_passes_float_type(context, .{ .close = options.close, .open = options.open });
}

fn is_math_call(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (!is_member(context, index)) return false;
    if (index < 2) return false;
    return std.mem.eql(u8, context.text(tokens[index - 2]), math_module);
}

fn call_passes_float_type(
    context: *const Context,
    options: struct { close: u32, open: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    var cursor = options.open + 1;
    var start = options.open + 1;

    for (0..options.close - options.open) |_| {
        if (cursor >= options.close) break;

        if (nested_group_after(context, .{ .close = options.close, .cursor = cursor })) |after| {
            cursor = after;

            continue;
        }

        if (tokens[cursor].is_punctuation(.comma)) {
            const kind = argument_type_kind(context, .{ .end = cursor, .start = start });
            if (kind == .float) return true;
            if (kind != .unknown) return false;

            start = cursor + 1;
        }

        cursor += 1;
    }

    return argument_type_kind(context, .{ .end = options.close, .start = start }) == .float;
}

fn generic_return_is_float(
    context: *const Context,
    function: FunctionView,
    return_span: Span,
    options: struct { call: u32, close: u32, open: u32 },
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(return_span.end() <= context.source.len);
    assert(options.open < options.close);

    const start = context.lexer_index_from(return_span.offset);
    const target = spelled_leaf_name(context, start) orelse return false;
    var parameters = function.parameters();
    var parameter_count: u32 = 0;
    var matched: ?u32 = null;

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const slot = parameter_count;

        parameter_count += 1;

        const named = parameter.name orelse continue;
        const type_span = parameter.type_span orelse continue;
        if (!std.mem.eql(u8, context.front_text(named), target)) continue;
        if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(type_span)), type_word)) {
            continue;
        }

        matched = slot;
    }

    const parameter_slot = matched orelse return false;

    const argument_count = call_argument_count(context, .{
        .close = options.close,
        .open = options.open,
    });

    const argument_slot = generic_argument_slot(context, .{
        .argument_count = argument_count,
        .call = options.call,
        .parameter_count = parameter_count,
        .parameter_slot = parameter_slot,
    }) orelse return false;

    const range = call_argument_at(context, .{
        .close = options.close,
        .open = options.open,
        .slot = argument_slot,
    }) orelse return false;

    return argument_type_kind(context, range) == .float;
}

fn generic_argument_slot(
    context: *const Context,
    options: struct {
        argument_count: u32,
        call: u32,
        parameter_count: u32,
        parameter_slot: u32,
    },
) ?u32 {
    assert(options.call < context.tokens.len);
    assert(options.parameter_slot < options.parameter_count);

    if (options.argument_count == options.parameter_count) return options.parameter_slot;
    if (!is_member(context, options.call)) return null;
    if (options.argument_count + 1 != options.parameter_count) return null;
    if (options.parameter_slot == 0) return null;

    const slot = options.parameter_slot - 1;

    assert(slot < options.argument_count);

    return slot;
}

fn spelled_leaf_name(context: *const Context, start: u32) ?[]const u8 {
    assert(start <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= context.tokens.len) return null;

        const token = context.tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        const text = context.text(token);

        if (token.is_punctuation(.bang)) {
            cursor += 1;

            continue;
        }

        if (error_set_prefix_after(context, cursor)) |after_bang| {
            cursor = after_bang;

            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            cursor = group_after(context, cursor);

            continue;
        }

        if (qualifies_a_type(token, text)) {
            cursor += 1;

            continue;
        }

        if (token.kind != .identifier) return null;

        if (std.mem.eql(u8, text, vector_builtin)) {
            cursor = vector_element(context, cursor) orelse return null;

            continue;
        }

        return text;
    }

    return null;
}

fn call_argument_count(context: *const Context, options: struct { close: u32, open: u32 }) u32 {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    var count: u32 = 0;
    var cursor = options.open + 1;
    var start = options.open + 1;

    for (0..options.close - options.open) |_| {
        if (cursor >= options.close) break;

        if (nested_group_after(context, .{ .close = options.close, .cursor = cursor })) |after| {
            cursor = after;

            continue;
        }

        if (tokens[cursor].is_punctuation(.comma)) {
            count += 1;
            start = cursor + 1;
        }

        cursor += 1;
    }

    if (trimmed_range(context, .{ .end = options.close, .start = start }) != null) count += 1;

    assert(count <= options.close - options.open);

    return count;
}

fn call_argument_at(
    context: *const Context,
    options: struct { close: u32, open: u32, slot: u32 },
) ?TokenRange {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    var current: u32 = 0;
    var cursor = options.open + 1;
    var start = options.open + 1;

    for (0..options.close - options.open) |_| {
        if (cursor >= options.close) break;

        if (nested_group_after(context, .{ .close = options.close, .cursor = cursor })) |after| {
            cursor = after;

            continue;
        }

        if (tokens[cursor].is_punctuation(.comma)) {
            if (current == options.slot) {
                return trimmed_range(context, .{ .end = cursor, .start = start });
            }

            current += 1;
            start = cursor + 1;
        }

        cursor += 1;
    }

    if (current != options.slot) return null;
    return trimmed_range(context, .{ .end = options.close, .start = start });
}

fn nested_group_after(
    context: *const Context,
    options: struct { close: u32, cursor: u32 },
) ?u32 {
    assert(options.cursor < options.close);
    assert(options.close < context.tokens.len);

    if (!context.tokens[options.cursor].opens_a_group_or_block()) return null;

    const partner = context.pairs.partner_of(options.cursor) orelse return null;
    if (partner >= options.close) return null;

    const after = partner + 1;

    assert(after <= options.close);

    return after;
}

fn argument_type_kind(context: *const Context, range: TokenRange) Operand {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = range;

    for (0..spelling_step_max) |_| {
        const trimmed = trimmed_range(context, current) orelse return .unknown;
        const tokens = context.tokens;
        const first = tokens[trimmed.start];
        if (first.kind != .identifier) return .unknown;

        const text = context.text(first);

        if (trimmed.start + 1 == trimmed.end) {
            if (names_a_float_type(text)) return .float;
            if (integer_type_of(context.front.language, text)) |kind| return kind;

            current = type_alias_range(context, trimmed.start) orelse return .unknown;

            continue;
        }

        if (!std.mem.eql(u8, text, vector_builtin)) return .unknown;

        const open = context.significant_after(trimmed.start) orelse return .unknown;
        if (open >= trimmed.end) return .unknown;
        if (!tokens[open].is_punctuation(.paren_open)) return .unknown;

        const close = context.pairs.partner_of(open) orelse return .unknown;
        if (close + 1 != trimmed.end) return .unknown;

        const element = vector_element(context, trimmed.start) orelse return .unknown;
        if (element >= close) return .unknown;

        current = .{ .end = close, .start = element };
    }

    return .unknown;
}

fn type_alias_range(context: *const Context, index: u32) ?TokenRange {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    const declaration_index = const_declaration_index(context, index) orelse return null;
    const declared = binding_at(context, declaration_index);

    if (declared.spelled) |spelled| {
        if (!std.mem.eql(u8, context.text(tokens[spelled]), type_word)) return null;
    }

    return declared.initializer;
}

fn trimmed_range(context: *const Context, range: TokenRange) ?TokenRange {
    const tokens = context.tokens;

    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var first: ?u32 = null;
    var last: u32 = range.start;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        if (!Token.is_significant(tokens[index].kind)) continue;

        if (first == null) first = index;

        last = index;
    }

    const start = first orelse return null;

    assert(start <= last);

    return .{ .end = last + 1, .start = start };
}

fn names_a_math_constant(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(is_member(context, index));

    if (index < 2) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[index - 2]), math_module)) return false;
    return scan.word_in(&math_constants, context.text(context.tokens[index]));
}

fn meets_a_float(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const function = context.function_at(context.tokens[index].offset) orelse return false;
    const range = context.range_of(function.span());

    var names = context.division_names().of(context, &.{
        .name = context.text(context.tokens[index]),
        .range = range,
        .role = .met,
    });

    for (range.start..range.end) |_| {
        const candidate = names.next() orelse return false;
        if (!balances_a_float(context, candidate, range)) continue;
        if (same_binding(context, index, context.tokens[candidate])) return true;
    }

    return false;
}

fn balances_a_float(context: *const Context, operand: u32, range: TokenRange) bool {
    const tokens = context.tokens;

    assert(operand >= range.start);
    assert(operand < range.end);

    const follows_a_dot = operand > range.start and tokens[operand - 1].is_punctuation(.dot);
    const precedes_a_dot = operand + 1 < range.end and tokens[operand + 1].is_punctuation(.dot);
    const leads = operand + 2 < range.end and !follows_a_dot;
    const trails = operand >= range.start + 2 and !precedes_a_dot;

    if (leads) {
        if (is_float_literal(context, operand + 2)) {
            if (is_balanced(context, operand + 1)) return true;
        }
    }

    if (!trails) return false;
    if (!is_float_literal(context, operand - 2)) return false;
    return is_balanced(context, operand - 1);
}

pub fn is_float_literal(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    const token = context.tokens[index];
    if (token.kind != .number) return false;
    return number_is_float(context.text(token));
}

fn is_balanced(context: *const Context, operator: u32) bool {
    assert(operator < context.tokens.len);
    assert(context.tokens[operator].end() <= context.source.len);

    return scan.word_in(&balanced_operators, context.text(context.tokens[operator]));
}

fn same_binding(context: *const Context, reference_index: u32, candidate: Token) bool {
    assert(reference_index < context.tokens.len);
    assert(candidate.end() <= context.source.len);

    const bindings = context.front.bindings();
    const first = bindings.reference_bound_named(context.tokens[reference_index].span()) orelse {
        return true;
    };

    const second = bindings.reference_bound_named(candidate.span()) orelse return true;
    return bindings.reference_at(first).resolution.bound ==
        bindings.reference_at(second).resolution.bound;
}

fn calls_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index + 1 >= context.tokens.len) return false;
    return context.tokens[index + 1].is_punctuation(.paren_open);
}

fn is_member(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const before = context.tokens[index - 1];
    if (!before.is_punctuation(.dot)) return false;
    return before.length == 1;
}

fn continues_a_chain(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index + 2 >= context.tokens.len) return false;
    if (context.tokens[index + 2].kind != .identifier) return false;
    return is_member(context, index + 2);
}

fn declaration_of(context: *const Context, index: u32) ?Declared {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    if (context.front.language == .zig) {
        if (zig_bound_declaration(context, index)) |held| return held;
    }

    const token = context.tokens[index];
    const name = context.text(token);
    const count: u32 = @intCast(context.tokens.len);

    if (context.function_at(token.offset)) |function| {
        if (parameter_spelled(context, function, name)) |start| {
            return .{ .initializer = null, .spelled = start };
        }

        if (context.front.language != .zig) {
            const span = function.span();

            const found = binding_within(context, &.{
                .end = context.lexer_index_from(span.end()),
                .name = name,
                .start = context.lexer_index_from(span.offset),
                .top_level = false,
            });

            if (found) |held| return held;
        }
    }

    return binding_within(context, &.{
        .end = count,
        .name = name,
        .start = 0,
        .top_level = true,
    });
}

fn zig_bound_declaration(context: *const Context, index: u32) ?Declared {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .zig);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(tokens[index].span()) orelse return null;
    const reference = bindings.reference_at(found);
    const binding = bindings.at(reference.resolution.bound);
    const declaration_index = context.lexer_index_at(binding.name.offset) orelse return null;

    if (capture_declared(context, declaration_index)) |captured| return captured;

    switch (binding.class) {
        .parameter => {
            if (declaration_index + 2 >= tokens.len) return null;
            if (!tokens[declaration_index + 1].is_punctuation(.colon)) return null;
            return .{ .initializer = null, .spelled = declaration_index + 2 };
        },
        .constant, .local => {
            if (declaration_index + 1 >= tokens.len) return null;

            const keyword = context.significant_before(declaration_index) orelse return null;
            if (!binds(tokens[keyword])) return null;
            return binding_at(context, declaration_index);
        },
        else => return null,
    }
}

fn capture_declared(context: *const Context, declaration_index: u32) ?Declared {
    const tokens = context.tokens;

    assert(declaration_index < tokens.len);
    assert(context.front.language == .zig);

    const capture = enclosing_capture(context, declaration_index) orelse return null;
    const before = context.significant_before(capture.pipe_open) orelse return null;

    if (tokens[before].exact_kind(ZigKind) == .arrow) {
        var held = switch_capture_declared(context, before) orelse return null;

        held.capture_pointer = capture.pointer;

        return held;
    }

    if (!tokens[before].is_punctuation(.paren_close)) return null;

    const open = context.pairs.open_of(before) orelse return null;
    const head = context.significant_before(open) orelse return null;
    const exact = tokens[head].exact_kind(ZigKind) orelse return null;

    return switch (exact) {
        .for_keyword => blk: {
            var held = for_capture_declared(context, .{
                .close = before,
                .open = open,
                .slot = capture.slot,
            }) orelse break :blk null;

            held.capture_pointer = capture.pointer;

            break :blk held;
        },
        .if_keyword, .while_keyword => .{
            .capture_mode = .optional,
            .capture_pointer = capture.pointer,
            .initializer = .{ .end = before, .start = open + 1 },
            .spelled = null,
        },
        else => null,
    };
}

fn enclosing_capture(context: *const Context, declaration_index: u32) ?Capture {
    const tokens = context.tokens;

    assert(declaration_index < tokens.len);
    assert(context.front.language == .zig);

    const before = context.significant_before(declaration_index) orelse return null;
    const pointer = tokens[before].is_punctuation(.star);
    var cursor = declaration_index;
    var slot: u32 = 0;

    for (0..parameter_count_max * 3) |_| {
        const previous = context.significant_before(cursor) orelse return null;
        const token = tokens[previous];

        if (token.exact_kind(ZigKind) == .pipe) {
            return .{ .pipe_open = previous, .pointer = pointer, .slot = slot };
        }

        if (token.is_punctuation(.comma)) {
            slot += 1;
            cursor = previous;

            continue;
        }

        if (token.is_punctuation(.star)) {
            cursor = previous;

            continue;
        }

        if (token.kind == .identifier) {
            cursor = previous;

            continue;
        }

        return null;
    }

    return null;
}

fn for_capture_declared(
    context: *const Context,
    options: struct { close: u32, open: u32, slot: u32 },
) ?Declared {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    var current: u32 = 0;
    var cursor = options.open + 1;
    var start = options.open + 1;
    var has_range = false;

    for (0..options.close - options.open) |_| {
        if (cursor >= options.close) break;

        const token = tokens[cursor];

        if (token.opens_a_group_or_block()) {
            if (context.pairs.partner_of(cursor)) |partner| {
                if (partner < options.close) {
                    cursor = partner + 1;

                    continue;
                }
            }
        }

        if (token.is_punctuation(.comma)) {
            if (current == options.slot) {
                if (has_range) return .{ .initializer = null, .known = .unsigned, .spelled = null };
                return .{
                    .capture_mode = .index,
                    .initializer = .{ .end = cursor, .start = start },
                    .spelled = null,
                };
            }

            current += 1;
            start = cursor + 1;
            cursor += 1;

            continue;
        }

        if (current == options.slot) {
            if (token.exact_kind(ZigKind) == .dot_dot) has_range = true;
        }

        cursor += 1;
    }

    if (current != options.slot) return null;
    if (has_range) return .{ .initializer = null, .known = .unsigned, .spelled = null };
    return .{
        .capture_mode = .index,
        .initializer = .{ .end = options.close, .start = start },
        .spelled = null,
    };
}

fn switch_capture_declared(context: *const Context, arrow_index: u32) ?Declared {
    const tokens = context.tokens;

    assert(arrow_index < tokens.len);
    assert(tokens[arrow_index].exact_kind(ZigKind) == .arrow);

    const tag = context.significant_before(arrow_index) orelse return null;
    if (tokens[tag].kind != .identifier) return null;

    const dot = context.significant_before(tag) orelse return null;
    if (!tokens[dot].is_punctuation(.dot)) return null;
    if (tokens[dot].length != 1) return null;

    const tag_name = context.text(tokens[tag]);
    const kind = switch_tag_kind(context, &.{ .arrow = arrow_index, .tag_name = tag_name });
    if (kind == .unknown) return null;
    return .{ .initializer = null, .known = kind, .spelled = null };
}

fn switch_tag_kind(
    context: *const Context,
    options: *const struct { arrow: u32, tag_name: []const u8 },
) Operand {
    const tokens = context.tokens;

    assert(options.arrow < tokens.len);
    assert(options.tag_name.len > 0);

    const enclosing = context.pairs.enclosing_at(tokens[options.arrow].offset) orelse {
        return field_operand_kind(context, options.tag_name);
    };

    if (tokens[enclosing.open].kind != .block_start) {
        return field_operand_kind(context, options.tag_name);
    }

    const close = context.significant_before(enclosing.open) orelse {
        return field_operand_kind(context, options.tag_name);
    };

    if (!tokens[close].is_punctuation(.paren_close)) {
        return field_operand_kind(context, options.tag_name);
    }

    const open = context.pairs.open_of(close) orelse {
        return field_operand_kind(context, options.tag_name);
    };

    const head = context.significant_before(open) orelse {
        return field_operand_kind(context, options.tag_name);
    };

    if (tokens[head].exact_kind(ZigKind) != .switch_keyword) {
        return field_operand_kind(context, options.tag_name);
    }

    if (open + 2 != close) return field_operand_kind(context, options.tag_name);
    if (tokens[open + 1].kind != .identifier) return field_operand_kind(context, options.tag_name);

    const container = switch_subject_container(context, open + 1) orelse {
        return field_operand_kind(context, options.tag_name);
    };

    const spelled = field_spelled(context, &.{
        .container = container,
        .name = options.tag_name,
    }) orelse return field_operand_kind(context, options.tag_name);

    return type_text_operand_kind(context.front.language, spelled);
}

fn switch_subject_container(context: *const Context, subject: u32) ?[]const u8 {
    const tokens = context.tokens;

    assert(subject < tokens.len);
    assert(tokens[subject].kind == .identifier);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(tokens[subject].span()) orelse return null;
    const reference = bindings.reference_at(found);
    const binding = bindings.at(reference.resolution.bound);
    const declaration_index = context.lexer_index_at(binding.name.offset) orelse return null;
    if (declaration_index + 2 >= tokens.len) return null;
    if (!tokens[declaration_index + 1].is_punctuation(.colon)) return null;

    var cursor = declaration_index + 2;

    for (0..spelling_step_max) |_| {
        if (cursor >= tokens.len) return null;

        const token = tokens[cursor];
        const text = context.text(token);

        if (qualifies_a_type(token, text)) {
            cursor += 1;

            continue;
        }

        if (token.kind != .identifier) return null;
        return text;
    }

    return null;
}

fn parameter_spelled(context: *const Context, function: View, name: []const u8) ?u32 {
    assert(function.span().end() <= context.source.len);
    assert(name.len > 0);

    const held = function.as_function() orelse return null;
    var parameters = held.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return null;
        const named = parameter.name orelse continue;
        const span = parameter.type_span orelse continue;

        if (!std.mem.eql(u8, context.front_text(named), name)) continue;
        return context.lexer_index_from(span.offset);
    }

    return null;
}

fn binding_within(
    context: *const Context,
    options: *const struct { end: u32, name: []const u8, start: u32, top_level: bool },
) ?Declared {
    const count: u32 = @intCast(context.tokens.len);

    assert(options.start <= options.end);
    assert(options.end <= count);
    assert(options.name.len > 0);

    var names = context.division_names().of(
        context,
        &.{
            .name = options.name,
            .range = .{
                .end = @min(options.end + 1, count),
                .start = @min(options.start + 1, count),
            },
            .role = if (options.top_level) .declared_in_file else .declared,
        },
    );

    for (options.start..options.end) |_| {
        const named = names.next() orelse return null;
        if (named + 1 >= count) return null;
        if (opens_a_binding(context, named - 1)) return binding_at(context, named);
    }

    return null;
}

fn opens_a_binding(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!binds(context.tokens[index])) return false;

    const before = context.significant_before(index) orelse return true;
    const token = context.tokens[before];
    if (token.is_punctuation(.star)) return false;
    return !token.closes_a_group();
}

fn binds(token: Token) bool {
    if (token.is_keyword(.constant)) return true;
    return token.is_keyword(.mutable);
}

fn binding_at(context: *const Context, named: u32) Declared {
    assert(named + 1 < context.tokens.len);
    assert(context.tokens[named].kind == .identifier);

    const tokens = context.tokens;
    const annotated = tokens[named + 1].is_punctuation(.colon);
    const spelled: ?u32 = if (annotated) named + 2 else null;
    const mark = statement_mark(context, named + 1);

    if (mark >= tokens.len) return .{ .initializer = null, .spelled = spelled };
    if (!tokens[mark].is_punctuation(.assign)) return .{ .initializer = null, .spelled = spelled };

    const start = mark + 1;

    return .{
        .initializer = .{ .end = statement_mark(context, start), .start = start },
        .spelled = spelled,
    };
}

fn statement_mark(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    const count: u32 = @intCast(context.tokens.len);
    if (start >= count) return count;

    const depth = context.pairs.depth_of(start);

    for (start..count) |position| {
        const index: u32 = @intCast(position);

        assert(index < count);

        const level = context.pairs.depth_of(index);
        if (level < depth) return index;
        if (level > depth) continue;

        const token = context.tokens[index];
        if (token.is_punctuation(.semicolon)) return index;
        if (token.is_punctuation(.assign)) return index;
    }

    return count;
}

fn spelled_operand_kind(context: *const Context, start: u32) Operand {
    assert(start <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= context.tokens.len) return .unknown;

        const token = context.tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        const text = context.text(token);

        if (token.kind != .identifier) return .unknown;
        if (names_a_float_type(text)) return .float;
        if (integer_type_of(context.front.language, text)) |kind| return kind;

        cursor = type_alias_initializer(context, cursor) orelse return .unknown;
    }

    return .unknown;
}

fn spelled_unwrapped_kind(context: *const Context, start: u32, mode: UnwrapMode) Operand {
    assert(start <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    return switch (mode) {
        .direct => spelled_operand_kind(context, start),
        .deref => spelled_deref_kind(context, start),
        .index => spelled_index_kind(context, start),
        .optional => spelled_optional_kind(context, start),
    };
}

fn spelled_deref_kind(context: *const Context, start: u32) Operand {
    const tokens = context.tokens;

    assert(start <= tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= tokens.len) return .unknown;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        if (token.is_punctuation(.star)) {
            const inner = skip_zig_type_qualifiers(context, cursor + 1);

            return spelled_operand_kind(context, inner);
        }

        if (token.kind != .identifier) return .unknown;

        cursor = type_alias_initializer(context, cursor) orelse return .unknown;
    }

    return .unknown;
}

fn spelled_index_kind(context: *const Context, start: u32) Operand {
    const tokens = context.tokens;

    assert(start <= tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;
    var saw_pointer = false;

    for (0..spelling_step_max) |_| {
        if (cursor >= tokens.len) return .unknown;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            const inner = skip_zig_type_qualifiers(context, group_after(context, cursor));

            return spelled_operand_kind(context, inner);
        }

        if (!saw_pointer) {
            if (token.is_punctuation(.star)) {
                saw_pointer = true;
                cursor = skip_zig_type_qualifiers(context, cursor + 1);

                continue;
            }
        }

        if (token.kind != .identifier) return .unknown;

        cursor = type_alias_initializer(context, cursor) orelse return .unknown;
    }

    return .unknown;
}

fn spelled_optional_kind(context: *const Context, start: u32) Operand {
    const tokens = context.tokens;

    assert(start <= tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= tokens.len) return .unknown;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        if (token.is_punctuation(.bang)) return spelled_operand_kind(context, cursor + 1);

        if (token.is_punctuation(.other)) {
            if (std.mem.eql(u8, context.text(token), unwrap_word)) {
                return spelled_operand_kind(context, cursor + 1);
            }

            return .unknown;
        }

        if (error_set_prefix_after(context, cursor)) |after_bang| {
            return spelled_operand_kind(context, after_bang);
        }

        if (token.kind != .identifier) return .unknown;

        cursor = type_alias_initializer(context, cursor) orelse return .unknown;
    }

    return .unknown;
}

fn skip_zig_type_qualifiers(context: *const Context, start: u32) u32 {
    const tokens = context.tokens;

    assert(start <= tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= tokens.len) break;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        const exact = token.exact_kind(ZigKind) orelse break;

        switch (exact) {
            .allowzero_keyword, .const_keyword, .volatile_keyword => {
                cursor += 1;
            },
            .addrspace_keyword, .align_keyword => {
                const next = context.significant_after(cursor) orelse break;
                if (!tokens[next].is_punctuation(.paren_open)) break;

                cursor = group_after(context, next);
            },
            else => break,
        }
    }

    assert(cursor >= start);
    assert(cursor <= tokens.len);

    return cursor;
}

fn spelled_is_float(context: *const Context, start: u32) bool {
    assert(start <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= context.tokens.len) return false;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (token.is_punctuation(.bang)) {
            cursor += 1;

            continue;
        }

        if (error_set_prefix_after(context, cursor)) |after_bang| {
            cursor = after_bang;

            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            cursor = group_after(context, cursor);

            continue;
        }

        if (qualifies_a_type(token, text)) {
            cursor += 1;

            continue;
        }

        if (token.kind != .identifier) return false;
        if (names_a_float_type(text)) return true;

        if (std.mem.eql(u8, text, vector_builtin)) {
            cursor = vector_element(context, cursor) orelse return false;

            continue;
        }

        cursor = type_alias_initializer(context, cursor) orelse return false;
    }

    return false;
}

fn type_alias_initializer(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (context.front.language == .zig) {
        const bindings = context.front.bindings();

        if (bindings.reference_bound_named(tokens[index].span())) |found| {
            const reference = bindings.reference_at(found);
            const binding = bindings.at(reference.resolution.bound);

            if (binding.class == .constant) {
                const declaration_index = context.lexer_index_at(binding.name.offset) orelse {
                    return null;
                };

                if (declaration_index + 1 >= tokens.len) return null;

                const keyword = context.significant_before(declaration_index) orelse return null;
                if (!binds(tokens[keyword])) return null;

                const declared = binding_at(context, declaration_index);
                const initializer = declared.initializer orelse return null;
                return initializer.start;
            }

            return null;
        }
    }

    const declared = binding_within(context, &.{
        .end = @intCast(tokens.len),
        .name = context.text(tokens[index]),
        .start = 0,
        .top_level = true,
    }) orelse return null;

    const initializer = declared.initializer orelse return null;
    return initializer.start;
}

fn error_set_prefix_after(context: *const Context, start: u32) ?u32 {
    const tokens = context.tokens;

    assert(start < tokens.len);
    assert(tokens[start].end() <= context.source.len);

    if (context.front.language != .zig) return null;

    const first = tokens[start];

    if (first.exact_kind(ZigKind) == .error_keyword) {
        const brace = context.significant_after(start) orelse return null;
        if (tokens[brace].kind != .block_start) return null;

        const close = context.pairs.partner_of(brace) orelse return null;
        const bang = context.significant_after(close) orelse return null;
        if (!tokens[bang].is_punctuation(.bang)) return null;

        const after = bang + 1;

        assert(after > start);
        assert(after <= tokens.len);

        return after;
    }

    if (first.kind != .identifier) return null;

    var cursor = start;

    for (0..spelling_step_max) |_| {
        const next = context.significant_after(cursor) orelse return null;

        if (tokens[next].is_punctuation(.bang)) {
            const after = next + 1;

            assert(after > start);
            assert(after <= tokens.len);

            return after;
        }

        if (!tokens[next].is_punctuation(.dot)) return null;
        if (tokens[next].length != 1) return null;

        const part = context.significant_after(next) orelse return null;
        if (tokens[part].kind != .identifier) return null;

        cursor = part;
    }

    return null;
}

fn qualifies_a_type(token: Token, text: []const u8) bool {
    assert(text.len == token.length);

    if (token.kind == .keyword) return true;
    if (token.is_punctuation(.star)) return true;
    if (!token.is_punctuation(.other)) return false;
    return std.mem.eql(u8, text, unwrap_word);
}

fn vector_element(context: *const Context, builtin: u32) ?u32 {
    assert(builtin < context.tokens.len);

    const open = builtin + 1;
    if (open >= context.tokens.len) return null;
    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    const depth = context.pairs.depth_of(open) + 1;

    assert(close > open);

    for (open + 1..close) |position| {
        const index: u32 = @intCast(position);
        if (!context.tokens[index].is_punctuation(.comma)) continue;
        if (context.pairs.depth_of(index) != depth) continue;

        assert(index < close);

        return index + 1;
    }

    return null;
}

fn file_member_spelled(context: *const Context, options: struct { start: u32, stop: u32 }) ?u32 {
    assert(options.start < options.stop);
    assert(options.stop <= context.tokens.len);

    if (context.front.language != .zig) return null;
    if (options.stop - options.start != 3) return null;

    const head = options.start;
    const function = context.function_at(context.tokens[head].offset) orelse return null;
    const first = context.lexer_index_from(function.span().offset);
    if (first >= context.tokens.len) return null;
    if (context.pairs.depth_of(first) != 0) return null;

    const receiver = context.text(context.tokens[head]);
    const spelled = parameter_spelled(context, function, receiver) orelse return null;
    if (!spells_the_file(context, spelled)) return null;

    const field = context.text(context.tokens[head + 2]);

    assert(field.len > 0);

    return file_field_spelled(context, field);
}

fn spells_the_file(context: *const Context, start: u32) bool {
    assert(start <= context.tokens.len);

    var cursor = start;

    for (0..spelling_step_max) |_| {
        if (cursor >= context.tokens.len) return false;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (qualifies_a_type(token, text)) {
            cursor += 1;

            continue;
        }

        if (token.kind != .identifier) return false;
        if (std.mem.eql(u8, text, self_type_builtin)) return true;
        return names_the_file_itself(context, text);
    }

    return false;
}

fn file_field_spelled(context: *const Context, name: []const u8) ?u32 {
    assert(name.len > 0);

    if (context.front.language != .zig) return null;

    const tokens = context.tokens;
    var names = declared_in_file(context, name);

    for (0..tokens.len) |_| {
        const index = names.next() orelse return null;
        const typed = index + 2;
        if (typed >= tokens.len) return null;
        if (!tokens[index + 1].is_punctuation(.colon)) continue;
        if (!opens_a_field(context, index)) continue;

        assert(typed < tokens.len);

        return typed;
    }

    return null;
}

fn opens_a_field(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const before = context.significant_before(index) orelse return true;
    const token = context.tokens[before];

    return switch (token.kind) {
        .block_end => true,
        .punctuation => |punctuation| switch (punctuation) {
            .comma, .semicolon => true,
            else => false,
        },
        else => false,
    };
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

test "a division with nothing after it stays inside the token stream" {
    try expect_count(.zig, "/", 1);
}

test "a division at the end of a body stays inside the token stream" {
    try expect_count(.zig, "fn f() void {\n    a = b /", 1);
}

test "a zig field chain is not a fraction" {
    try expect_count(.zig, "fn f(self: Grid) u32 {\n    return self.count / self.width;\n}\n", 1);
}

test "a zig member the file declares as a float is a float" {
    const source = "const Size = struct {\n    height: f64,\n};\n\n" ++
        "const Bounds = struct {\n    top: f64,\n\n    fn span(self: Bounds) f64 {\n" ++
        "        return self.top;\n    }\n};\n\n" ++
        "fn scale(size: Size, bounds: Bounds) f64 {\n" ++
        "    return size.height / bounds.span();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig local spelled like a foreign member leaves the member an integer" {
    const source = "fn throttle() u64 {\n    const ns_per_s: f64 = 1e9;\n    _ = ns_per_s;\n" ++
        "    return std.time.ns_per_s / 30;\n}\n";

    try expect_count(.zig, source, 1);
}

test "a zig member the file declares as an integer still reports" {
    const source = "const Size = struct {\n    height: u32,\n};\n\n" ++
        "const Other = struct {\n    height: f64,\n};\n\n" ++
        "fn half(size: Size, other: Size) u32 {\n" ++
        "    return size.height / other.height;\n}\n";

    try expect_count(.zig, source, 1);
}

test "a zig member resolved through its receiver's declared type is a float" {
    const declared = "const Size = struct {\n    height: f64,\n};\n\n" ++
        "const Box = struct {\n    height: u32,\n};\n\n" ++
        "fn scale(group: Size, target: f64) f64 {\n    return target / group.height;\n}\n";

    const integer = "const Size = struct {\n    height: f64,\n};\n\n" ++
        "const Box = struct {\n    height: u32,\n};\n\n" ++
        "fn scale(box: Box, target: u32) u32 {\n    return target / box.height;\n}\n";

    try testing.expect_quiet(@This(), .zig, declared);
    try expect_count(.zig, integer, 1);
}

test "a zig member of a type the file qualifies by its own name is a float" {
    const qualified = "const Glyph = @This();\n\n" ++
        "pub const Size = struct {\n    height: f64,\n};\n\n" ++
        "const Constraint = struct {\n    height: u32,\n\n" ++
        "    fn scale(group: Glyph.Size, target: f64) f64 {\n" ++
        "        return target / group.height;\n    }\n};\n";

    const integer = "const Glyph = @This();\n\n" ++
        "pub const Size = struct {\n    height: f64,\n};\n\n" ++
        "const Constraint = struct {\n    height: u32,\n\n" ++
        "    fn scale(constraint: Glyph.Constraint, target: u32) u32 {\n" ++
        "        return target / constraint.height;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, qualified);
    try expect_count(.zig, integer, 1);
}

test "a zig float parameter is quiet" {
    const source = "fn f(a: f32, b: f32) f32 {\n    return a / b;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a power of two divisor only shifts an unsigned operand" {
    const source = "fn f(a: u32, b: i32) i32 {\n    const c = a / 4;\n    return b / 4 + c;\n}\n";

    try expect_count(.zig, source, 1);
}

test "a remainder reports only a signed operand" {
    const source = "fn f(a: u32, b: i32) i32 {\n    const c = a % 4;\n    return b % 4 + c;\n}\n";
    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "remainder") != null);
}

test "a rust name a let rebinds before its use loses its declared type" {
    const shadowed = "fn f(total: i64) -> u32 {\n    let total = total.unsigned_abs();\n" ++
        "    (total % 60) as u32\n}\n";

    const scoped = "fn f(total: i64) -> i64 {\n    {\n" ++
        "        let total = total.unsigned_abs();\n    }\n    total % 60\n}\n";

    const initializer = "fn f(total: i64) -> i64 {\n    let total = total % 60;\n    total\n}\n";

    try testing.expect_quiet(@This(), .rust, shadowed);
    try expect_count(.rust, scoped, 1);
    try expect_count(.rust, initializer, 1);
}

test "a rust name bound to a cast takes the type it names" {
    const shifted = "fn run(kinds: &[Kind]) -> usize {\n    let held = kinds[0] as usize;\n" ++
        "    held / 64\n}\n";

    const divided = "fn run(kinds: &[Kind]) -> usize {\n    let held = kinds[0] as usize;\n" ++
        "    held / 6\n}\n";

    const signed = "fn run(kinds: &[Kind]) -> i64 {\n    let held = kinds[0] as i64;\n" ++
        "    held / 64\n}\n";

    const rebound = "fn run(kinds: &[Kind]) -> i64 {\n    let held = kinds[0] as usize;\n" ++
        "    let held = signed(held);\n    held / 64\n}\n";

    try testing.expect_quiet(@This(), .rust, shifted);
    try expect_count(.rust, divided, 1);
    try expect_count(.rust, signed, 1);
    try expect_count(.rust, rebound, 1);
}

test "a zig name that meets a float literal is a float" {
    const compared = "fn run(color: Color) f32 {\n    const range = color.most - color.least;\n" ++
        "    if (range == 0.0) return 0;\n    return (color.red - color.green) / range;\n}\n";

    const member = "fn run(color: Color) u32 {\n    const range = color.most - color.least;\n" ++
        "    if (color.range == 0.0) return 0;\n    return color.red / range;\n}\n";

    const constant = "fn run(angle: Angle) f32 {\n    return math.pi / angle.held;\n}\n";

    try testing.expect_quiet(@This(), .zig, compared);
    try testing.expect_quiet(@This(), .zig, constant);
    try expect_count(.zig, member, 1);
}

test "a rust division of declared integers is reported" {
    try expect_count(.rust, "fn f(a: u32, b: u32) -> u32 {\n    a / b\n}\n", 1);
}

test "a rust division with decisive integer evidence is reported" {
    const source = "fn f(items: &[u32], x: u32) -> usize {\n    let a = items.len() / 2;\n" ++
        "let b = x as u64 / y as u64;\n    a + b as usize\n}\n";

    try expect_count(.rust, source, 2);
}

test "a rust number with a trailing dot is read as a float" {
    const source =
        \\const K: f32 = 9.0;
        \\
        \\fn first(b: f32) -> f32 {
        \\    K / 2.0 + b
        \\}
        \\
        \\fn second(b: f32) -> f32 {
        \\    K / 2. + b
        \\}
        \\
        \\fn third() -> f32 {
        \\    K / 2.
        \\}
        \\
        \\fn zero_dot(x: f64) -> f64 {
        \\    let a = 0. / (x - x);
        \\    let b = x / 2.;
        \\    a + b
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .rust, source);
}

test "an index, a tuple field, or a cast to a float is no integer evidence" {
    const quiet = "fn f(t: &[f32; 8], start: f32, end: f32, count: usize, scale: Scale) " ++
        "-> f32 {\n    let a = (t[3] - t[2]).squared() / ((t[5] - t[2]) * (t[4] - t[2]));\n" ++
        "    let b = (end - start) / (count + 1) as f32;\n    let c = a / scale.0;\n" ++
        "    a + b + c\n}\n";

    const reported = "fn f(t: &[u32; 8], count: usize, scale: Scale) -> u32 {\n" ++
        "    let a = t[3] / 2;\n    let b = (count + 1) / 2;\n    let c = scale.0 / 2;\n" ++
        "    a + b + c\n}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try expect_count(.rust, reported, 3);
}

test "a zig unwrap keeps the full dividend before it" {
    const source = "fn f(w: W) u64 {\n    return w.start.?.ns / std.time.ns_per_us;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 12 }});
}

test "a rust division without integer evidence is quiet" {
    const source = "fn f(a: f64, b: f64) -> f64 {\n    let c = a / b;\n    let d = 1.5 / 2.0;\n" ++
        "let e = x as f64 / y as f64;\n    let g = self.count / self.width;\n" ++
        "c + d + e + g\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a zig member of a parameter typed by an inline struct takes that field's type" {
    const floats = "fn depth(v: struct { near: f32, far: f32 }) f32 {\n" ++
        "    return v.far / (v.far - v.near);\n}\n";

    const integers = "fn depth(v: struct { near: u32, far: u32 }) u32 {\n" ++
        "    return v.far / v.near;\n}\n";

    try testing.expect_quiet(@This(), .zig, floats);
    try expect_count(.zig, integers, 1);
}

test "a zig operand that reads a float name is a float" {
    const source = "fn sum(a: f32, b: f32) f32 {\n    return (a + b) / 2;\n}\n\n" ++
        "fn negated(a: f32) f32 {\n    return -a / 2;\n}\n\n" ++
        "fn dereferenced(a: *const f32) f32 {\n    return a.* / 2;\n}\n\n" ++
        "fn indexed(a: [4]f32) f32 {\n    return a[0] / 2;\n}\n\n" ++
        "fn unwrapped(a: ?f32) f32 {\n    return a.? / 2;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig local takes the float its initializer reads" {
    const source = "fn absolute(x: f32) f32 {\n    const ax = @abs(x);\n" ++
        "    return 0 / ax;\n}\n\n" ++
        "fn reinterpreted(x: u64) f64 {\n    const ax = @as(f64, @bitCast(x));\n" ++
        "    return 0 / ax;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig operand that reads only integer names still reports" {
    const source = "fn integers(a: u32, b: u32) u32 {\n    return (a + b) / 3;\n}\n\n" ++
        "fn element(a: [4]u32) u32 {\n    return a[0] / 3;\n}\n\n" ++
        "fn length(a: []const f32) usize {\n    return a.len / 3;\n}\n\n" ++
        "fn local(a: u32) u32 {\n    const half = a + 1;\n    return half / 3;\n}\n";

    try expect_count(.zig, source, 4);
}

test "a compound division or remainder is a division" {
    const zig = "fn compound(a: u32, b: u32) u32 {\n    var x = a;\n    x /= b;\n" ++
        "    return x;\n}\n\nfn compound_remainder(a: i32, b: i32) i32 {\n" ++
        "    var x: i32 = a;\n    x %= b;\n    return x;\n}\n";

    const rust = "fn f(a: u32, b: u32) -> u32 {\n    let mut x: u32 = a;\n    x /= b;\n    x\n}\n";

    try testing.expect_anchors(@This(), .zig, zig, &.{ .{ 3, 5 }, .{ 9, 5 } });
    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 3, 5 }});
}

test "a zig comptime float, long double, float vector, or float alias is a float" {
    const source = "fn comptime_value(a: comptime_float) comptime_float {\n" ++
        "    return a / 2;\n}\n\n" ++
        "fn comptime_cast(comptime x: f32) comptime_float {\n" ++
        "    return @as(comptime_float, x) / 2;\n}\n\n" ++
        "fn long_double(a: c_longdouble) c_longdouble {\n    return a / 2;\n}\n\n" ++
        "fn vector(a: @Vector(4, f32), b: @Vector(4, f32)) @Vector(4, f32) {\n" ++
        "    return a / b;\n}\n\nconst T = f32;\n\nfn aliased(a: T) T {\n    return a / 2;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig integer vector or integer alias still reports" {
    const source = "fn vector_integer(a: @Vector(4, u32), b: @Vector(4, u32)) " ++
        "@Vector(4, u32) {\n" ++
        "    return a / b;\n}\n\nconst U = u32;\n\nfn aliased_integer(a: U, b: U) U {\n" ++
        "    return a / b;\n}\n";

    try expect_count(.zig, source, 2);
}

test "a zig field the file struct declares at top level is read" {
    const source = "height: f32,\n\nconst Self = " ++ "@This();\n\n" ++
        "fn third(self: Self) f32 {\n    return self.height / 3;\n}\n\n" ++
        "fn third_pointer(self: *Self) f32 {\n    return self.height / 3;\n}\n\n" ++
        "fn third_this(self: *const @This()) f32 {\n    return self.height / 3;\n}\n\n" ++
        "fn third_any(x: anytype) f32 {\n    return x.height / 3;\n}\n";

    const integer = "height: u32,\n\nconst Self = " ++ "@This();\n\n" ++
        "fn third(self: Self) u32 {\n    return self.height / 3;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
    try expect_count(.zig, integer, 1);
}

test "a zig identifier starting with float is not a float conversion" {
    const source = "fn f(float_count: u32, floats: u32, total: u32, float_bits: u32) u32 {\n" ++
        "    const a = float_count / 3;\n    const b = floats / 3;\n" ++
        "    const c = total / float_bits;\n    return a + b + c;\n}\n";

    const builtin = "fn f(x: u32) f32 {\n    return @floatFromInt(x) / 3;\n}\n";

    try expect_count(.zig, source, 3);
    try testing.expect_quiet(@This(), .zig, builtin);
}

test "a float inside an argument or index does not hide an integer operand" {
    const source = "fn pick(x: f32) u32 {\n    return @intFromFloat(x);\n}\n\n" ++
        "fn f(table: []const u32, x: f32) u32 {\n    const a = pick(1.5) / 3;\n" ++
        "    const b = table[@intFromFloat(x * 1.5)] / 3;\n    return a + b;\n}\n";

    try expect_count(.zig, source, 2);
}

test "a condition, label, or range does not attach to a division operand" {
    const shifts = "fn f(flag: bool, x: u32, a: []const u8, n: u32) u32 {\n" ++
        "    var m: u32 = n;\n    if (x > 5) m /= 2;\n" ++
        "    const r = if (flag) n / 2 else n;\n    _ = a[0..n / 2];\n" ++
        "    const b = blk: {\n        break :blk n / 2;\n    };\n" ++
        "    return m + r + b;\n}\n";

    const condition_float = "fn f(x: f32, n: u32) u32 {\n" ++
        "    return if (x > 0.5) n / 3 else n;\n}\n";

    try testing.expect_quiet(@This(), .zig, shifts);
    try expect_count(.zig, condition_float, 1);
}

test "a zig capture, struct constant, or block-scoped local keeps its own declaration" {
    const captures = "const Value = union(enum) {\n    flt: f32,\n    num: u32,\n};\n\n" ++
        "fn f(values: []f32, opt: ?f32, err: !f32, val: Value) void {\n" ++
        "    for (values) |x| _ = x / 3;\n    for (values) |*x| x.* /= 3;\n" ++
        "    if (opt) |x| _ = x / 3;\n    if (err) |x| _ = x / 3 else |_| {}\n" ++
        "    switch (val) {\n        .flt => |x| _ = x / 3,\n" ++
        "        .num => |y| _ = y,\n    }\n}\n";

    const struct_const = "const Layout = struct {\n    const gap: f32 = 4;\n\n" ++
        "    fn third() f32 {\n        return gap / 3;\n    }\n};\n";

    const shadowed = "fn f() void {\n    {\n        const x: f32 = 1.0;\n" ++
        "        _ = x / 3;\n    }\n    {\n        const x: u32 = 10;\n" ++
        "        _ = x / 3;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, captures);
    try testing.expect_quiet(@This(), .zig, struct_const);
    try expect_count(.zig, shadowed, 1);
}

test "a zig function returning a fallible or optional float is read as a float" {
    const quiet = "fn width() !f32 {\n    return 1.0;\n}\n\n" ++
        "fn height() ?f32 {\n    return 1.0;\n}\n\n" ++
        "fn f() !f32 {\n    const a = (try width()) / 2;\n" ++
        "    const b = (height() orelse return 0) / 2;\n    return a + b;\n}\n";

    const integer = "fn width() !u32 {\n    return 1;\n}\n\n" ++
        "fn f() !u32 {\n    return (try width()) / 3;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, integer, 1);
}

test "a zig file or struct unsigned constant, hex or large shift, and hex float are read" {
    const constants = "const limit: u32 = 100;\nconst half: u32 = limit / 2;\n\n" ++
        "const S = struct {\n    const stride: u32 = 8;\n\n" ++
        "    fn run() u32 {\n        return limit / 2 + stride / 2 + half;\n    }\n};\n";

    const literals = "fn f(a: u64) u64 {\n    const x = a / 8192;\n" ++
        "    const y = a / 0x10;\n    const z = a / 1_024;\n" ++
        "    _ = 0x1.8p3 / 3;\n    return x + y + z;\n}\n";

    const non_shift = "const limit: u32 = 100;\nconst third: u32 = limit / 3;\n";

    try testing.expect_quiet(@This(), .zig, constants);
    try testing.expect_quiet(@This(), .zig, literals);
    try expect_count(.zig, non_shift, 1);
}

test "a zig slice length or unsigned field shifts by a power of two" {
    const quiet = "const List = struct {\n    count: u32,\n    items: []const u8,\n\n" ++
        "    fn half(self: List) usize {\n" ++
        "        return self.items.len / 2 + self.count / 2;\n    }\n};\n";

    const reported = "const List = struct {\n    count: u32,\n    items: []const u8,\n\n" ++
        "    fn third(self: List) usize {\n" ++
        "        return self.items.len / 3 + self.count / 3;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 2);
}

test "a zig call taking a float type argument or generic float return is a float" {
    const std_math = "fn f(x: i32, value: Value) f64 {\n" ++
        "    const a = 1 / std.math.pow(f64, 10, x);\n" ++
        "    const b = std.math.floatEps(f32) / 2;\n" ++
        "    const c = std.math.floatMax(f64) / 2;\n" ++
        "    const d = std.math.floatMin(f64) / 2;\n" ++
        "    const e = std.math.floatTrueMin(f64) / 2;\n" ++
        "    const g = std.math.lossyCast(f64, x) / 2;\n" ++
        "    const h = std.math.inf(f64) / 2;\n" ++
        "    const i = std.math.nan(f64) / 2;\n" ++
        "    const j = value.toFloat(f16) / 2;\n" ++
        "    const eps = std.math.floatEps(f32);\n" ++
        "    return a + b + c + d + e + g + h + i + j + eps / 2;\n}\n";

    const generic = "const Real = f64;\n\n" ++
        "fn half(comptime T: type) T {\n    return 0;\n}\n\n" ++
        "fn parse(comptime T: type, text: []const u8) !T {\n    _ = text;\n    return 0;\n}\n\n" ++
        "const Value = struct {\n    raw: f64,\n\n" ++
        "    fn toFloat(self: Value, comptime T: type) T {\n" ++
        "        return @floatCast(self.raw);\n    }\n};\n\n" ++
        "fn f(v: Value, text: []const u8) !f64 {\n" ++
        "    const a = half(f64) / 2;\n    const b = half(Real) / 2;\n" ++
        "    const c = (try parse(f64, text)) / 2;\n" ++
        "    const d = v.toFloat(f16) / 2;\n" ++
        "    const e = Value.toFloat(v, f32) / 2;\n" ++
        "    return a + b + c + d + e;\n}\n";

    const reported = "fn half(comptime T: type) T {\n    return 0;\n}\n\n" ++
        "fn bits(comptime T: type) u32 {\n    return @bitSizeOf(T);\n}\n\n" ++
        "fn f(buf: []const u8, x: f64, alloc: Allocator) !u32 {\n" ++
        "    const y: f64 = 1.5;\n" ++
        "    const a = foreign_pick(1.5) / 3;\n" ++
        "    const b = foreign_pick(x) / 3;\n" ++
        "    const c = foreign_pick(y) / 3;\n" ++
        "    const d = std.mem.readInt(u32, buf, .little) / 3;\n" ++
        "    const e = std.math.lossyCast(u32, x) / 3;\n" ++
        "    const g = std.math.floatMantissaBits(f64) / 3;\n" ++
        "    const h = @sizeOf(f64) / 3;\n" ++
        "    const i = (try alloc.alloc(f64, 4)).len / 3;\n" ++
        "    const j = alloc.alloc(f64, 4).len / 3;\n" ++
        "    const k = half(u32) / 3;\n" ++
        "    const m = bits(f64) / 3;\n" ++
        "    return a + b + c + d + e + g + h + i + j + k + m;\n}\n";

    try testing.expect_quiet(@This(), .zig, std_math);
    try testing.expect_quiet(@This(), .zig, generic);
    try expect_count(.zig, reported, 11);
}

test "a zig division flowing directly into a float builtin is quiet" {
    const quiet = "fn f(request: Request, a: Other, b: Other, c: Other, flag: bool) f64 {\n" ++
        "    const r1 = @ceil((request.limit - request.start) / request.step);\n" ++
        "    const r2 = @floor(a / b);\n    const r3 = @round(a / b);\n" ++
        "    const r4 = @trunc(a / b);\n    const r5 = @sqrt(a / b);\n" ++
        "    const r6 = @intFromFloat(a / b);\n    const r7 = @floatCast(a / b);\n" ++
        "    const r8 = @round(1 + a / b);\n    const r9 = @ceil((a / b) + 1);\n" ++
        "    const r10 = @sin(a / b);\n" ++
        "    const r11 = @floor(if (flag) (a / b) else c);\n" ++
        "    const r12 = @mulAdd(Real, a / b, c, c);\n" ++
        "    return r1 + r2 + r3 + r4 + r5 + r6 + r7 + r8 + r9 + r10 + r11 + r12;\n}\n";

    const reported = "fn f(values: []const f64, a: u32, b: u32, x: f64) f64 {\n" ++
        "    const r1 = @floor(values[a / b]);\n" ++
        "    const r2 = @floor(values[(a / b)]);\n" ++
        "    const r3 = @floor(lookup(a / b));\n" ++
        "    const r4 = @floor(@floatFromInt(a / b));\n" ++
        "    const r5 = @floor(if (a / b > 0) x else 0);\n" ++
        "    const r6 = @floor(blk: {\n        const n = a / b;\n" ++
        "        break :blk values[n];\n    });\n" ++
        "    const r7 = @intFromFloat(x) / 3;\n" ++
        "    const r8 = @floatFromInt(a / b);\n" ++
        "    return r1 + r2 + r3 + r4 + r5 + r6 + r7 + r8;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 8);
}

test "a zig remainder on compile-time known non-negative signed constants is quiet" {
    const quiet = "const day: i64 = 86_400;\n" ++
        "pub const hour: i64 = 60 * 60;\n" ++
        "const span: i64 = 24 * hour;\n" ++
        "const zero: i64 = 0;\n" ++
        "const page: i64 = 1 << 12;\n\n" ++
        "const Clock = struct {\n    const step: i64 = 3600;\n\n" ++
        "    fn verify(x: i64) i64 {\n" ++
        "        const local_day: i64 = 86_400;\n" ++
        "        assert(day % 3600 == 0);\n        assert(local_day % 3600 == 0);\n" ++
        "        assert(span % hour == 0);\n        assert(day % step == 0);\n" ++
        "        assert(zero % 3600 == 0);\n        assert(page % 4096 == 0);\n" ++
        "        assert(day % (60 * 60) == 0);\n" ++
        "        return x - day % 3600;\n    }\n};\n\n" ++
        "comptime {\n    assert(day % 3600 == 0);\n}\n";

    const reported = "const day: i64 = 86_400;\n" ++
        "const neg_day: i64 = -86_400;\n" ++
        "const neg_step: i64 = -3600;\n\n" ++
        "fn runtime_cases(param: i64, n: i64) i64 {\n" ++
        "    var mutable_day: i64 = 86_400;\n" ++
        "    const dynamic: i64 = read();\n" ++
        "    const a = neg_day % 3600;\n    const b = mutable_day % 3600;\n" ++
        "    const c = param % 3600;\n    const d = day % n;\n" ++
        "    const e = day % -3600;\n    const g = day % (-3600);\n" ++
        "    const h = day % neg_step;\n    const i = day % 0;\n" ++
        "    const j = -day % 3600;\n    const k = dynamic % 3600;\n" ++
        "    const m = day / 4;\n" ++
        "    return a + b + c + d + e + g + h + i + j + k + m;\n}\n\n" ++
        "fn shadowed_param(day: i64) i64 {\n    return day % 3600;\n}\n\n" ++
        "fn shadowed_var() i64 {\n    var day: i64 = 86_400;\n    return day % 3600;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 13);
}

test "a zig unsigned expression, cast, deref, index, or capture shifts by a power of two" {
    const quiet = "const Box = struct {\n    rows: u32,\n    values: []const u32,\n};\n\n" ++
        "fn shifts(\n" ++
        "    low: u32,\n    high: u32,\n    at: usize,\n    text: []const u8,\n" ++
        "    box: Box,\n    ptr: *const u32,\n    opt: ?u32,\n" ++
        "    values: []const u32,\n    arr: [4]u32,\n    many: [*]const u32,\n" ++
        "    mutable: []u32,\n" ++
        ") u64 {\n" ++
        "    var total: u64 = 0;\n" ++
        "    total += low + (high - low) / 2;\n" ++
        "    total += (low + high) / 2;\n" ++
        "    total += (text.len - at) / 2;\n" ++
        "    total += (box.rows - 1) / 2;\n" ++
        "    total += (2 * low + 1) / 2;\n" ++
        "    total += (high -% low) / 2;\n" ++
        "    total += (high +| low) / 2;\n" ++
        "    total += (high & 0xff) / 2;\n" ++
        "    total += (low << 2) / 2;\n" ++
        "    total += @as(u64, low) / 2;\n" ++
        "    total += (@as(u64, low) + @as(u64, high)) / 2;\n" ++
        "    total += ptr.* / 2;\n" ++
        "    total += opt.? / 2;\n" ++
        "    total += values[0] / 2;\n" ++
        "    total += arr[1] / 2;\n" ++
        "    total += many[0] / 2;\n" ++
        "    total += box.values[0] / 2;\n" ++
        "    for (values) |value| total += value / 2;\n" ++
        "    for (mutable) |*item| item.* /= 2;\n" ++
        "    for (box.values) |value| total += value / 2;\n" ++
        "    if (opt) |value| total += value / 2;\n" ++
        "    return total;\n}\n";

    const reported = "fn non_shifts(\n" ++
        "    low: u32,\n    high: u32,\n    a: i32,\n    b: i32,\n" ++
        "    ptr: *const i32,\n    opt: ?i32,\n    signed: []const i32,\n" ++
        "    unknown_val: Other,\n" ++
        ") i64 {\n" ++
        "    var total: i64 = 0;\n" ++
        "    total += (high - low) / 3;\n" ++
        "    total += (a - b) / 2;\n" ++
        "    total += @as(i64, low) / 2;\n" ++
        "    total += ptr.* / 2;\n" ++
        "    total += opt.? / 2;\n" ++
        "    total += signed[0] / 2;\n" ++
        "    total += (-1 + a) / 2;\n" ++
        "    total += (low + unknown_val) / 2;\n" ++
        "    total += (10 - 3) / 2;\n" ++
        "    for (signed) |value| total += value / 2;\n" ++
        "    return total;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 10);
}

test "a zig multiplicative chain is read as the full dividend" {
    const float_chains = "const Size = struct {\n    height: f64,\n};\n\n" ++
        "const Box = struct {\n    height: u32,\n};\n\n" ++
        "fn half() f32 {\n    return 0.5;\n}\n\n" ++
        "fn floats(\n    a: f32,\n    b: f32,\n    ptr: *const f32,\n" ++
        "    arr: [4]f32,\n    group: Size,\n) f64 {\n" ++
        "    const r1 = a * 2 / 3;\n    const r2 = a / 2 / 3;\n" ++
        "    const r3 = a % 2 / 3;\n    const r4 = 2 * a / 3;\n" ++
        "    const r5 = a * -2 / 3;\n    const r6 = 1.5 * 2 / 3;\n" ++
        "    const r7 = 2 * 1.5 / 3;\n    const r8 = group.height * 2 / 3;\n" ++
        "    const r9 = ptr.* * 2 / 3;\n    const r10 = arr[0] * 2 / 3;\n" ++
        "    const r11 = (a + b) * 2 / 3;\n    const r12 = half() * 2 / 3;\n" ++
        "    return r1 + r2 + r3 + r4 + r5 + r6 + r7 + r8 + r9 + r10 + r11 + r12;\n}\n";

    const unsigned_shifts = "const Box = struct {\n    rows: u32,\n};\n\n" ++
        "fn shifts(x: u32, y: u32, items: []const u8, box: Box, ptr: *const u32) u64 {\n" ++
        "    var total: u64 = 0;\n" ++
        "    total += x * 4 / 2;\n    total += 4 * x / 2;\n" ++
        "    total += x / 2 / 2;\n    total += x % 4 / 2;\n" ++
        "    total += x *% 4 / 2;\n    total += x *| 4 / 2;\n" ++
        "    total += x / 2 * 4 / 2;\n    total += 2 * items.len / 2;\n" ++
        "    total += x * box.rows / 2;\n    total += (x + y) * 4 / 2;\n" ++
        "    total += ptr.* * 4 / 2;\n" ++
        "    return total;\n}\n";

    const anchors = "fn progress(\n    completed_items: u32,\n    estimated_total: u32,\n" ++
        "    n: u32,\n    signed: i32,\n    items: []const u8,\n) u64 {\n" ++
        "    const a = completed_items * 100 / estimated_total;\n" ++
        "    const b = n * 3 / 5;\n" ++
        "    const c = signed * 4 / 2;\n" ++
        "    const d = signed * items.len / 2;\n" ++
        "    const e = n / 2 / 3;\n" ++
        "    const g = n / 3 / 2;\n" ++
        "    const h = 1 + completed_items * 100 / estimated_total;\n" ++
        "    return a + b + c + d + e + g + h;\n}\n";

    try testing.expect_quiet(@This(), .zig, float_chains);
    try testing.expect_quiet(@This(), .zig, unsigned_shifts);
    try testing.expect_anchors(@This(), .zig, anchors, &.{
        .{ 8, 15 },
        .{ 9, 15 },
        .{ 10, 15 },
        .{ 11, 15 },
        .{ 12, 15 },
        .{ 13, 15 },
        .{ 14, 19 },
    });
}

test "a zig bitwise not of an unsigned value shifts by a power of two" {
    const quiet = "fn f(mask: u32) u32 {\n" ++
        "    const first = (~mask) / 2;\n" ++
        "    const second = (~mask & 0xff) / 2;\n" ++
        "    const inverted = ~mask;\n" ++
        "    const max = ~@as(u64, 0);\n" ++
        "    return first + second + inverted / 2 + max / 2;\n" ++
        "}\n";

    const signed = "fn f(mask: i32) i32 {\n    return (~mask) / 2;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, signed, 1);
}

test "a zig comptime unsigned literal, size builtin, or maxInt shifts by a power of two" {
    const quiet = "const kib = 1024;\nconst word_bits = @bitSizeOf(u64);\n" ++
        "const max = std.math.maxInt(u64);\n\n" ++
        "fn f() u64 {\n" ++
        "    const a: u32 = 4096 / 64;\n" ++
        "    const b: u32 = (4096 + 0) / 64;\n" ++
        "    const c: u32 = kib / 64;\n" ++
        "    const d: u32 = word_bits / 2 - 1;\n" ++
        "    const e: u64 = max / 2 + 1;\n" ++
        "    const g: u64 = math.maxInt(u64) / 2;\n" ++
        "    const h: usize = @sizeOf(u64) / 4;\n" ++
        "    return a + b + c + d + e + g + h;\n}\n";

    const reported = "const neg = -1024;\n\n" ++
        "fn f() i64 {\n" ++
        "    const a: i64 = -4096 / 64;\n" ++
        "    const b: i64 = neg / 64;\n" ++
        "    const c: i64 = math.maxInt(i64) / 2;\n" ++
        "    const d: u32 = 4096 / 3;\n" ++
        "    return a + b + c + d;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 4);
}

test "a division anchors at its leading unary operator or postfix dividend" {
    const rust_source = "fn f(x: i32, p: &i32) -> i32 {\n" ++
        "    let a = -x / 3;\n" ++
        "    let b = !x / 3;\n" ++
        "    let c = *p / 3;\n" ++
        "    let d = 1 - x / 3;\n" ++
        "    let e = &x / 3;\n" ++
        "    let f = &mut x / 3;\n" ++
        "    let g = x & x / 3;\n" ++
        "    a + b + c + d + e + f + g\n}\n";

    const zig_source = "fn f(x: i32, y: u32, o: ?u32, p: *const u32) i32 {\n" ++
        "    const r1 = -x / 3;\n" ++
        "    const r2 = ~y / 3;\n" ++
        "    const r3 = -%x / 3;\n" ++
        "    const r4 = o.? / 3;\n" ++
        "    const r5 = p.* / 3;\n" ++
        "    const r6 = 1 - x / 3;\n" ++
        "    return r1 + @as(i32, @intCast(r2 + r4 + r5)) + r3 + r6;\n}\n";

    try testing.expect_anchors(@This(), .rust, rust_source, &.{
        .{ 2, 13 },
        .{ 3, 13 },
        .{ 4, 13 },
        .{ 5, 17 },
        .{ 6, 13 },
        .{ 7, 13 },
        .{ 8, 17 },
    });

    try testing.expect_anchors(@This(), .zig, zig_source, &.{
        .{ 2, 16 },
        .{ 3, 16 },
        .{ 4, 16 },
        .{ 5, 16 },
        .{ 6, 16 },
        .{ 7, 20 },
    });
}

test "TIGER-1760 a rust or odin division anchors at the first factor of its dividend" {
    const rust_source = "fn f(a: i32, x: i32, s: &str, v: &[u8]) -> Result<i32, Error> {\n" ++
        "    let b = a * x / 3;\n" ++
        "    let c = a * -x / 3;\n" ++
        "    let d = -x as i64 / 3;\n" ++
        "    let e = a - x as i64 as i32 / 3;\n" ++
        "    let g = std::mem::size_of::<u64>() / 2;\n" ++
        "    let h = Vec::<Vec<u8>>::with_capacity(v.len()).len() / 2;\n" ++
        "    let i = s.parse::<u32>()? / 2;\n" ++
        "    let j = if a > 1 { a } else { x } / 3;\n" ++
        "    let k = a\n        * x\n        / 3;\n" ++
        "    Ok(b)\n}\n";

    const rust_macros = "fn f(a: i32, x: i32, s: &str) -> Result<(), Error> {\n" ++
        "    show!(a * x / 3);\n" ++
        "    show!(a, -x as i64 / 3);\n" ++
        "    show!(a - x as i32 / 3);\n" ++
        "    show!(std::mem::size_of::<u64>() / 2);\n" ++
        "    show!(Vec::<[u8; 4]>::new().len() / 2);\n" ++
        "    show!(s.parse::<u32>()? / 2);\n" ++
        "    show!(a > x / 3);\n" ++
        "    Ok(())\n}\n";

    const odin_source = "package p\n\n" ++
        "f :: proc(a: int, x: int, y: f32) -> int {\n" ++
        "    b := a * x / 3\n" ++
        "    c := a * -x / 3\n" ++
        "    d := a * cast(int)y / 3\n" ++
        "    e := a - 2 * x / 3\n" ++
        "    return b + c + d + e\n}\n";

    try testing.expect_anchors(@This(), .rust, rust_source, &.{
        .{ 2, 13 },
        .{ 3, 13 },
        .{ 4, 13 },
        .{ 5, 17 },
        .{ 6, 13 },
        .{ 7, 13 },
        .{ 8, 13 },
        .{ 9, 13 },
        .{ 10, 13 },
    });

    try testing.expect_anchors(@This(), .rust, rust_macros, &.{
        .{ 2, 11 },
        .{ 3, 14 },
        .{ 4, 15 },
        .{ 5, 11 },
        .{ 6, 11 },
        .{ 7, 11 },
        .{ 8, 15 },
    });

    try testing.expect_anchors(@This(), .odin, odin_source, &.{
        .{ 4, 10 },
        .{ 5, 10 },
        .{ 6, 10 },
        .{ 7, 14 },
    });
}

test "odin reports integer division on integer evidence and ignores float or floored remainder" {
    const reported = "package p\n\n" ++
        "split :: proc(total: int, parts: int) -> int {\n    return total / parts\n}\n\n" ++
        "shared :: proc(total, parts: int) -> int {\n    return total / parts\n}\n\n" ++
        "third :: proc(n: int) -> int {\n    return n / 3\n}\n\n" ++
        "length :: proc(xs: []u8) -> int {\n    return len(xs) / 2 + cap(xs) / 2\n}\n\n" ++
        "converted :: proc(x: f64) -> int {\n    return int(x) / 2 + cast(int)x / 2\n}\n\n" ++
        "rem :: proc(n: int) -> int {\n    return n % 3\n}\n\n" ++
        "unsigned_third :: proc(n: u32) -> u32 {\n    return n / 3\n}\n";

    const quiet = "package p\n\n" ++
        "import \"core:math\"\n\n" ++
        "floats :: proc(a: f64, b: f64, s: Size) -> f64 {\n" ++
        "    x := a / 2\n    y := a / b\n    z := s.width / 2\n" ++
        "    w := f64(s.count) / 2\n    u := cast(f64)s.count / 2\n" ++
        "    return x + y + z + w + u\n}\n\n" ++
        "explicit :: proc(n: int, d: int, u: u32) -> int {\n" ++
        "    a := math.floor_div(n, d)\n    b := n %% d\n    c := u / 2\n    e := u % 3\n" ++
        "    return a + b + int(c + e)\n}\n";

    try testing.expect_anchors(@This(), .odin, reported, &.{
        .{ 4, 12 },
        .{ 8, 12 },
        .{ 12, 12 },
        .{ 16, 12 },
        .{ 16, 26 },
        .{ 20, 12 },
        .{ 20, 25 },
        .{ 24, 12 },
        .{ 28, 12 },
    });
    try testing.expect_quiet(@This(), .odin, quiet);
}

test "an odin division reads a copied, converted, or measured operand by its value" {
    const source =
        \\package p
        \\
        \\copied :: proc(n: int, x: f64) -> f64 {
        \\    n, x := n, x
        \\    m := n
        \\    return f64(m / 2) + x / 2
        \\}
        \\
        \\converted :: proc(n: i64, xs: []f64) -> f64 {
        \\    n := uint(n)
        \\    count := len(xs)
        \\    whole := cast(int)xs[0]
        \\    share := f64(len(xs))
        \\    half := cast(f64)len(xs)
        \\    picked := pick(len(xs))
        \\    held := f64(n / 3 + uint(count / 2) + uint(whole / 2))
        \\    return held + share / 2 + half / 2 + picked / 2
        \\}
        \\
        \\shifted :: proc(n: int) -> u32 {
        \\    half := u32(n)
        \\    return half / 2 + half % 3 + half / 3
        \\}
        \\
        \\pick :: proc(n: int) -> f64 {
        \\    return f64(n)
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 6, 16 },
        .{ 16, 17 },
        .{ 16, 30 },
        .{ 16, 48 },
        .{ 22, 34 },
    });
}

test "an odin division follows copies up to its bound" {
    const gpa = std.testing.allocator;

    for ([_]struct { u32, u32 }{ .{ 15, 1 }, .{ 16, 0 }, .{ 200, 0 } }) |held| {
        const copies, const expected = held;

        const source = try testing.source_in_steps(gpa, copies, .{
            .first = "package p\n\nchain :: proc(n0: int) -> int {\n",
            .next = "    n{[index]d} := n{[before]d}\n",
            .last = "    return n{[count]d} / 2\n}}\n",
        });

        defer gpa.free(source);

        try expect_count(.odin, source, expected);
    }
}

test "an odin division reads the type of the declaration in scope" {
    const source =
        \\package p
        \\
        \\later_block :: proc() -> f64 {
        \\    m := 2.5
        \\    r := m / 2
        \\
        \\    {
        \\        m: int = 4
        \\        _ = m
        \\    }
        \\
        \\    return r
        \\}
        \\
        \\nested_procedure :: proc() -> f64 {
        \\    helper :: proc(m: int) -> int {
        \\        return m
        \\    }
        \\
        \\    _ = helper(1)
        \\    m := 2.5
        \\    return m / 2
        \\}
        \\
        \\loop_header :: proc() -> f64 {
        \\    for i: int = 0; i < 2; i += 1 {
        \\        _ = i
        \\    }
        \\
        \\    i := 2.5
        \\    return i / 2
        \\}
        \\
        \\inner_block :: proc() -> int {
        \\    m := 2.5
        \\    _ = m
        \\
        \\    {
        \\        m: int = 4
        \\        return m / 2
        \\    }
        \\}
        \\
        \\parameters :: proc(total, parts: int) -> f64 {
        \\    shared := total / parts
        \\
        \\    {
        \\        total := 2.5
        \\        return total / 2 + f64(shared)
        \\    }
        \\}
        \\
        \\named_result :: proc(n: int) -> (share: int) {
        \\    share = n
        \\    share = share / 2
        \\    return
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 40, 16 },
        .{ 45, 15 },
        .{ 55, 13 },
    });
}
