const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value_captures = @import("assert_return_value_captures.zig");
const assert_return_value_checks = @import("assert_return_value_checks.zig");
const assert_return_value_declared = @import("assert_return_value_declared.zig");
const assert_return_value_flags = @import("assert_return_value_flags.zig");
const assert_return_value_groups = @import("assert_return_value_groups.zig");
const assert_return_value_javascript = @import("assert_return_value_javascript.zig");
const assert_return_value_languages = @import("assert_return_value_languages.zig");
const assert_return_value_payload = @import("assert_return_value_payload.zig");
const assert_return_value_strings = @import("assert_return_value_strings.zig");
const assert_return_value_types = @import("assert_return_value_types.zig");
const closed_types = @import("closed_types.zig");
const languages = @import("../../linter.zig").languages;
const number_types = @import("number_types.zig");
const remote_domains = @import("remote_domains.zig");
const rust_paths = @import("../rust_paths.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const Declaration = scylla.View.Declaration;
const Extent = NameUses.Extent;
const Function = scylla.View.Function;
const Imports = @import("../../linter.zig").Imports;
const Language = scylla.Language;
const NameUses = @import("../name_uses.zig");
const OdinResolver = @import("../odin_resolver.zig");
const Parameter = scylla.View.Parameter;
const PythonAssign = scylla.python.Assign;
const PythonKind = scylla.python.Kind;
const PythonView = scylla.python.View;
const ResultSlots = assert_return_value_languages.ResultSlots;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const ZigView = scylla.zig.View;
const scan = scylla.scan;

const AssertWindow = struct {
    after: ?u32 = null,
    before: u32,
};

pub const BlockSite = struct {
    block: View,
    site: View,
};

const ExpressionBodyOptions = struct {
    name: []const u8,
    spelled: []const u8,
};

const IndexBrackets = struct {
    depth: u32 = 0,
    inside: u32 = 0,
    marks: u64 = 0,

    const depth_max: u32 = 64;

    fn step(
        brackets: *IndexBrackets,
        context: *const Context,
        value: []const Token,
        index: usize,
    ) void {
        assert(index < value.len);
        assert(brackets.inside <= brackets.depth);

        const token = value[index];

        if (token.is_punctuation(.bracket_open)) {
            const level = brackets.depth;

            brackets.depth += 1;

            if (level >= depth_max) return;

            const previous = significant_previous(value, index) orelse return;
            if (!assert_return_value_checks.ends_an_operand(context, value, previous)) return;

            brackets.marks |= @as(u64, 1) << @intCast(level);
            brackets.inside += 1;

            return;
        }

        if (!token.is_punctuation(.bracket_close)) return;
        if (brackets.depth == 0) return;

        brackets.depth -= 1;

        if (brackets.depth >= depth_max) return;

        const bit = @as(u64, 1) << @intCast(brackets.depth);
        if (brackets.marks & bit == 0) return;

        brackets.marks &= ~bit;
        brackets.inside -= 1;
    }
};

const CallParens = struct {
    depth: u32 = 0,
    inside: u32 = 0,
    marks: u64 = 0,

    const depth_max: u32 = 64;

    fn step(parens: *CallParens, context: *const Context, value: []const Token, index: usize) void {
        assert(index < value.len);
        assert(parens.inside <= parens.depth);

        const token = value[index];

        if (token.is_punctuation(.paren_open)) {
            const level = parens.depth;

            parens.depth += 1;

            if (level >= depth_max) return;
            if (!opens_a_forwarded_call(context, value, index)) return;

            parens.marks |= @as(u64, 1) << @intCast(level);
            parens.inside += 1;

            return;
        }

        if (!token.is_punctuation(.paren_close)) return;
        if (parens.depth == 0) return;

        parens.depth -= 1;

        if (parens.depth >= depth_max) return;

        const bit = @as(u64, 1) << @intCast(parens.depth);
        if (parens.marks & bit == 0) return;

        parens.marks &= ~bit;
        parens.inside -= 1;
    }
};

const CaptureBars = struct {
    open: bool = false,

    fn step(bars: *CaptureBars, context: *const Context, value: []const Token, index: usize) bool {
        assert(index < value.len);
        assert(value.len <= context.tokens.len);

        if (context.front.language != .zig) return false;
        if (!std.mem.eql(u8, context.text(value[index]), capture_bar)) return false;

        if (bars.open) {
            bars.open = false;

            return true;
        }

        bars.open = opens_a_capture(context, value, index);

        return bars.open;
    }
};

const DottedPath = struct {
    head: Token,
    tail: []const u8,
};

const ModuleImportResolution = union(enum) {
    imported: []const u8,
    non_import,
    unbound,
};

const OdinHashState = struct {
    disallowed_cleared: ?u32 = null,
    disallowed_offset: ?u32 = null,
    mix_cleared: ?u32 = null,
    mix_offset: ?u32 = null,
};

pub const Path = struct {
    count: u32,
    segments: [path_segment_count_max][]const u8,
};

const PythonGenericWrapper = enum {
    annotated,
    optional,
    @"union",
};

const PythonBinding = union(enum) {
    collected,
    value: PythonView,
};

const PythonTarget = struct {
    target: PythonView,
    value: PythonView,
};

const SteppedPath = struct {
    path: Path,
    stepped: bool,
};

const TypeItem = struct {
    depth: u32,
    text: []const u8,
};

const Write = struct {
    computed: bool,
    declares: bool,
    exempt_mix: bool = false,
    offset: u32,
    value: []const Token = &.{},
};

const WriteSite = struct {
    block: View,
    site_offset: u32,
    target: Span,
};

const ZigHashState = struct {
    checked_cleared: ?u32 = null,
    checked_offset: ?u32 = null,
    mix_cleared: ?u32 = null,
    mix_offset: ?u32 = null,
};

const ZigMixKind = enum {
    checked,
    mix,
    none,
};

const ZigOperatorFlags = struct {
    checked: bool = false,
    mix: bool = false,
    shift: bool = false,

    fn classify(
        flags: ZigOperatorFlags,
        options: struct { allow_shifts: bool, named: bool },
    ) ZigMixKind {
        if (options.named) {
            if (!options.allow_shifts) {
                if (!flags.mix) {
                    if (flags.shift) return .checked;
                }
            }
        }

        if (flags.mix) return .mix;

        if (options.allow_shifts) {
            if (flags.shift) return .mix;
        }

        return .none;
    }

    fn record_punctuation(
        flags: *ZigOperatorFlags,
        context: *const Context,
        value: []const Token,
        index: usize,
    ) bool {
        assert(index < value.len);
        assert(value.len <= context.tokens.len);

        if (!operates_on_the_return(context, value, index)) return false;

        const text = context.text(value[index]);

        if (scan.word_in(&zig_wrapping_operators, text)) {
            flags.mix = true;
        } else if (scan.word_in(&zig_shift_operators, text)) {
            flags.shift = true;
        } else {
            flags.checked = true;
        }

        return true;
    }
};

const ZigWriteRhs = struct {
    declares: bool,
    offset: u32,
    tokens: []const Token,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Assert all function arguments and return values, pre/postconditions and " ++
                "invariants. A function must not operate blindly on data it has not checked.\"",
        },
    },
    .code = "TS026",
    .default_on = false,
    .description = "A function asserts the value it returns, so a wrong result fails where it " ++
        "was computed.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "assert-return-value",
    .severity = .information,
    .summary = "Assert a function's return value before returning it",
    .url = "",
};

pub const alias_depth_max: u32 = 4;
const angle_close = ">";
const angle_open = "<";
pub const angles = [_][]const u8{ angle_open, angle_close };

const arithmetic = [_][]const u8{
    "%",
    "%%",
    "%%=",
    "*",
    "*%",
    "**",
    "*|",
    "+",
    "+%",
    "++",
    "+|",
    "-",
    "-%",
    "--",
    "-|",
    "/",
    "//",
    "<<",
    "<<|",
    ">>",
    ">>>",
};

const arithmetic_builtins = [_][]const u8{
    "@addWithOverflow",
    "@divCeil",
    "@divExact",
    "@divFloor",
    "@divTrunc",
    "@mod",
    "@mulAdd",
    "@mulWithOverflow",
    "@rem",
    "@shlExact",
    "@shlWithOverflow",
    "@shrExact",
    "@subWithOverflow",
};

const arithmetic_go = [_][]const u8{ "%", "*", "+", "-", "/", "<<", ">>" };
pub const bitwise = [_][]const u8{ "&", "&^", "^", "|", "~" };
const capture_bar = "|";
pub const comparisons = [_][]const u8{ "!=", "!==", "<=", "==", "===", ">=" };
const composite_openers = [_][]const u8{ "[", "new", "{" };
const group_depth_max: u32 = 8;
const python_target_count_max: u32 = 256;
const import_path_max: u32 = 256;
const increment_operators = [_][]const u8{ "++", "--" };

const leaving_words = [_][]const u8{
    "@panic",
    "break",
    "continue",
    "panic",
    "raise",
    "return",
    "throw",
    "unreachable",
};

const literals = [_][]const u8{
    "False",
    "None",
    "True",
    "false",
    "nil",
    "null",
    "true",
    "undefined",
    "unreachable",
};

const math_modules = [_][]const u8{ "Math", "math" };
const matrix_product = "@";
const module_scope: u32 = 0;
const negation = "-";

const operand_separators = [_][]const u8{
    ",",
    ":",
    ";",
    "=",
    "?",
    "and",
    "catch",
    "else",
    "if",
    "or",
    "orelse",
};

pub const path_segment_count_max: u32 = 8;
const pointer_caret = "^";
const pointer_casts = [_][]const u8{ "@alignCast", "@ptrCast", "@ptrFromInt" };
const pointer_sigils = [_][]const u8{ "&", "*", "**" };
const postfix_count_max: u32 = 4;
const postfix_operators = [_][]const u8{ "!", ".*", "?" };
const prefix_operator_count_max: u32 = 4;
const prefix_stars = [_][]const u8{ "*", "**" };
const python_builtin_numeric_types = [_][]const u8{ "complex", "float", "int" };
const python_math_builtins = [_][]const u8{ "abs", "max", "min", "pow", "round", "sum" };
const python_math_modules = [_][]const u8{ "cmath", "math" };
const python_numbers_types = [_][]const u8{ "Complex", "Integral", "Number", "Rational", "Real" };

const python_numeric_types = [_][]const u8{
    "Complex",
    "Decimal",
    "Fraction",
    "Integral",
    "Number",
    "Rational",
    "Real",
    "complex",
    "float",
    "int",
};

const python_type_stack_max: u32 = 16;
const python_type_steps_max: u32 = 64;

const python_typing_annotated_paths = [_][]const u8{
    "typing.Annotated",
    "typing_extensions.Annotated",
};

const python_typing_optional_paths = [_][]const u8{
    "typing.Optional",
    "typing_extensions.Optional",
};

const python_typing_union_paths = [_][]const u8{
    "typing.Union",
    "typing_extensions.Union",
};

const reference_peel_max: u32 = 4;
const return_markers = [_][]const u8{ "->", ":" };
const root_node: u32 = 0;

const rust_numeric_types = [_][]const u8{
    "f128",
    "f16",
    "f32",
    "f64",
    "i128",
    "i16",
    "i32",
    "i64",
    "i8",
    "isize",
    "u128",
    "u16",
    "u32",
    "u64",
    "u8",
    "usize",
};

const rust_transparent_wrappers = [_][]const u8{ "Ok", "Some" };
const script_numeric_constructors = [_][]const u8{ "BigInt", "Number" };
const script_numeric_types = [_][]const u8{ "bigint", "number" };
const spelled_type_max: u32 = 256;
pub const step_core_max: u32 = 20;
const step_operators = [_][]const u8{ "+", "+|", "-", "-|" };
const success_flag_name = "ok";
const tail_depth_max: u32 = 8;
const type_coercions = [_][]const u8{ "@as", "as" };
const typescript_null_names = [_][]const u8{ "null", "undefined" };
const walrus_operator = ":=";
const wrapper_markers = [_][]const u8{ "?", "!" };
const wrapper_peel_max: u32 = 4;
const zig_backing_casts = [_][]const u8{ "@backingInt", "@" ++ "intFromEnum" };

const zig_hash_callees = [_][]const u8{
    "hash",
    "hash32",
    "hash64",
    "hashString",
    "hashUint32",
    "hashUint32WithSeed",
    "hashUint64",
    "hashUint64WithSeed",
    "hashWithSeed",
    "hash_inline",
};

const zig_leading_type_calls = [_][]const u8{ "@as", "@mulAdd", "lossyCast" };
const zig_non_failing_casts = [_][]const u8{ "@as", "@bitCast", "@intFromPtr" };

const zig_math_builtins = [_][]const u8{
    "@abs",
    "@bitReverse",
    "@byteSwap",
    "@ceil",
    "@clz",
    "@cos",
    "@ctz",
    "@exp",
    "@exp2",
    "@floor",
    "@fma",
    "@log",
    "@log10",
    "@log2",
    "@max",
    "@min",
    "@popCount",
    "@round",
    "@sin",
    "@sqrt",
    "@tan",
    "@trunc",
};

const zig_numeric_types = [_][]const u8{
    "c_char",
    "c_int",
    "c_long",
    "c_longdouble",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
    "comptime_float",
    "comptime_int",
    "f128",
    "f16",
    "f32",
    "f64",
    "f80",
    "isize",
    "usize",
};

const zig_mix_compound_operators = [_][]const u8{ "*%=", "+%=", "-%=", "^=" };
const zig_rotation_callees = [_][]const u8{ "rotl", "rotr" };
const zig_shift_operators = [_][]const u8{ "<<", ">>" };
const zig_wrapping_operators = [_][]const u8{ "*%", "+%", "-%", "^", "~" };

pub fn run(context: *const Context, sink: *Sink) void {
    var nodes = support.functions_and_bound_lambdas(context);

    for (0..context.front.node_count()) |_| {
        const node = nodes.next() orelse break;
        if (assert_return_value_javascript.is_augmented_lambda(node)) continue;

        const function = node.as_function() orelse continue;
        const position = support.bound_name_of(context, node);
        const name = if (position) |held| support.bound_name_text(context, held) else "";
        const returns = support.returns_span(context, function);

        const bound_type = if (returns == null)
            assert_return_value_languages.bound_lambda_return_type(context, node)
        else
            null;

        var spelled_buffer: [spelled_type_max]u8 = undefined;

        const spelled = without_type_comments(
            context,
            if (returns) |span| context.span_text(span) else bound_type orelse "",
            &spelled_buffer,
        );

        const slots = assert_return_value_languages.result_slots(context, function);

        if (position != null) assert(name.len > 0);
        if (returns) |span| assert(spelled.len <= span.length);

        if (!return_type_is_numeric(context, node, &slots, spelled)) continue;

        const body = block_of(function) orelse {
            report_expression_body_node(context, sink, node, &.{
                .name = name,
                .spelled = spelled,
            });

            continue;
        };

        assert(body.category() == .block);

        if (!carries_a_value(context, .{ .body = body, .node = node }, spelled)) continue;

        if (node == .javascript) {
            assert_return_value_javascript.report_returns(context, sink, &.{
                .body = body,
                .name = name,
                .node = node,
                .spelled = spelled,
            });

            continue;
        }

        report_a_return(context, sink, &.{
            .body = body,
            .name = name,
            .node = node,
            .slots = &slots,
            .spelled = spelled,
        });

        report_a_tail(context, sink, body, name);
    }
}

fn without_type_comments(
    context: *const Context,
    spelled: []const u8,
    buffer: *[spelled_type_max]u8,
) []const u8 {
    assert(spelled.len <= context.source.len);

    const span = assert_return_value_languages.slice_span(&.{
        .slice = spelled,
        .source = context.source,
    }) orelse
        return spelled;
    const tokens = context.tokens_in(span);

    for (tokens) |token| {
        if (token.kind == .comment) break;
    } else return spelled;

    var length: usize = 0;
    var end: ?u32 = null;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const text = context.text(token);
        const spaced = if (end) |held| held < token.offset else false;
        const need = text.len + @intFromBool(spaced);

        if (length + need > buffer.len) return spelled;

        if (spaced) {
            buffer[length] = ' ';
            length += 1;
        }

        @memcpy(buffer[length..][0..text.len], text);
        length += text.len;
        end = token.end();
    }

    assert(length <= spelled.len);

    return buffer[0..length];
}

fn return_type_is_numeric(
    context: *const Context,
    node: View,
    slots: *const ResultSlots,
    spelled: []const u8,
) bool {
    assert(node.span().end() <= context.source.len);
    assert(spelled.len <= context.source.len);

    if (slots.count > 0) return slots_have_numeric(slots);
    if (spelled.len == 0) return true;

    if (context.front.language == .typescript) {
        const peel_promise = assert_return_value_languages.is_async_javascript_function(node);

        return is_typescript_numeric_type(context, spelled, peel_promise);
    }

    return is_numeric(context, spelled);
}

fn slots_have_numeric(slots: *const ResultSlots) bool {
    assert(slots.count > 0);

    for (slots.slice()) |slot| {
        if (slot.is_a_number) return true;
    }

    return false;
}

fn report_expression_body_node(
    context: *const Context,
    sink: *Sink,
    node: View,
    options: *const ExpressionBodyOptions,
) void {
    assert(node.span().end() <= context.source.len);
    assert(options.name.len <= context.source.len);

    if (node == .javascript) {
        if (node.javascript.kind() == .arrow_function) {
            assert_return_value_javascript.report_expression_body(
                context,
                sink,
                node.javascript,
                &.{ .name = options.name, .spelled = options.spelled },
            );
        }

        return;
    }

    report_an_expression_body(context, sink, node, options);
}

pub fn block_of(function: Function) ?View {
    assert(function.view.as_function() != null);

    var body = function.body() orelse return null;
    if (body.category() != .block) return null;

    if (body == .rust) {
        if (body.rust.kind() == .expr_block) {
            if (body.rust.child_first_of(.block)) |inner| body = .{ .rust = inner };
        }
    }

    assert(body.index() > function.view.index());
    assert(body.span().offset >= function.view.span().offset);

    return body;
}

fn report_an_expression_body(
    context: *const Context,
    sink: *Sink,
    node: View,
    options: *const ExpressionBodyOptions,
) void {
    assert(node.span().end() <= context.source.len);
    assert(options.name.len <= context.source.len);
    assert(options.spelled.len <= context.source.len);

    if (node.category() != .lambda) return;

    if (options.spelled.len == 0) {
        if (context.conventions.returns_are_spelled) {
            if (context.front.language != .rust) return;
        }
    }

    const function = node.as_function() orelse return;
    const raw_value = function.body() orelse node.children().last() orelse return;
    const value = if (raw_value.category() == .@"return")
        raw_value.child_first() orelse return
    else
        raw_value;

    assert(value.index() > node.index());

    switch (value.category()) {
        .call, .expression => {},
        else => return,
    }

    const tokens = sequence_value(context, without_comments(context.tokens_in(value.span())));
    if (spells_a_composite(context, tokens)) return;
    if (!is_computed(context, tokens)) return;

    assert(tokens.len > 0);

    report_a_value(sink, raw_value.span(), options.name);
}

fn report_a_return(
    context: *const Context,
    sink: *Sink,
    options: *const struct {
        body: View,
        name: []const u8,
        node: View,
        slots: *const ResultSlots,
        spelled: []const u8,
    },
) void {
    assert(options.body.span().end() <= context.source.len);
    assert(options.node.span().end() <= context.source.len);

    const span = options.body.span();

    assert(options.body.category() == .block);

    for (assert_return_value_checks.nodes_inside(context, .@"return", options.body)) |position| {
        const statement = context.view(position);
        const held = statement.span();

        assert(statement.category() == .@"return");

        if (!covers(.{ .inner = held, .outer = span })) continue;
        if (!owns(.{ .node = options.node, .statement = statement })) continue;
        if (returns_a_closure(context, statement)) continue;
        if (returns_a_composite(context, statement)) continue;

        if (!return_should_report(context, &.{
            .block = options.body,
            .slots = options.slots,
            .spelled = options.spelled,
            .statement = statement,
        })) continue;

        assert(held.end() <= span.end());

        report_a_value(sink, held, options.name);
    }
}

fn report_a_tail(context: *const Context, sink: *Sink, body: View, name: []const u8) void {
    assert(body.span().end() <= context.source.len);
    assert(name.len <= context.source.len);

    const tail = tail_within(context, body) orelse return;
    const bare = returned_value(context, context.tokens_in(tail.span()));

    assert(body.category() == .block);
    assert(tail.index() > body.index());

    if (bare.len == 0) return;
    if (spells_a_tuple(context, bare)) return;
    if (is_literal_tokens(context, bare)) return;

    const expression_computed = is_computed(context, bare);

    const write_offset: ?u32 = if (expression_computed)
        null
    else
        computed_write_offset(context, .{ .block = body, .site = tail }, bare);

    if (!expression_computed) {
        if (write_offset == null) return;
    }

    const window: AssertWindow = .{ .after = write_offset, .before = tail.span().offset };

    if (value_is_checked(
        context,
        .{ .block = body, .site = tail },
        bare,
        expression_computed,
        window,
    )) {
        return;
    }

    if (asserted_or_guarded_before_value(context, tail, bare)) return;

    assert(bare.len > 0);

    report_a_value(sink, tail.span(), name);
}

fn tail_within(context: *const Context, body: View) ?View {
    assert(body.span().end() <= context.source.len);

    var tail = support.tail_site(context, body) orelse return null;

    for (0..tail_depth_max) |_| {
        if (tail.category() != .block) return tail;

        const inner = support.tail_site(context, tail) orelse return null;

        assert(inner.index() > tail.index());

        tail = inner;
    }

    return null;
}

fn report_a_value(sink: *Sink, span: Span, name: []const u8) void {
    assert(span.length > 0);
    assert(name.len <= std.math.maxInt(u32));

    const named = scan.utf8_or(&.{ .bytes = name, .fallback = "the name" });

    assert(named.len <= @max(name.len, "the name".len));
    if (name.len > 0) assert(named.len > 0);

    if (named.len == 0) {
        sink.report(span, "the function returns an unasserted value");

        return;
    }

    sink.report_formatted(span, "the function {s} returns an unasserted value", .{named});
}

pub fn covers(options: struct { inner: Span, outer: Span }) bool {
    if (options.inner.offset < options.outer.offset) return false;
    if (options.inner.end() > options.outer.end()) return false;

    assert(options.inner.length <= options.outer.length);

    return true;
}

fn carries_a_value(
    context: *const Context,
    options: struct { body: View, node: View },
    spelled: []const u8,
) bool {
    assert(options.body.span().end() <= context.source.len);
    assert(options.node.span().end() <= context.source.len);
    assert(spelled.len <= context.source.len);

    if (spelled.len > 0) return scylla.Calls.is_value(spelled);

    if (context.conventions.returns_are_spelled) {
        const rust_closure = context.front.language == .rust and options.node.category() == .lambda;
        if (!rust_closure) return false;
    }

    if (tail_within(context, options.body) != null) return true;

    const outer = options.body.span();

    assert(outer.end() <= context.source.len);

    for (assert_return_value_checks.nodes_inside(context, .@"return", options.body)) |position| {
        const statement = context.view(position);

        assert(statement.category() == .@"return");

        if (!covers(.{ .inner = statement.span(), .outer = outer })) continue;
        if (!owns(.{ .node = options.node, .statement = statement })) continue;

        var values = statement.children();
        if (values.next() != null) return true;
    }

    return false;
}

fn owns(options: struct { node: View, statement: View }) bool {
    assert(options.node.as_function() != null);
    assert(options.statement.category() == .@"return");

    const outer = options.statement.enclosing_function() orelse return false;

    assert(outer.index() < options.statement.index());

    if (std.meta.eql(outer.span(), options.node.span())) return true;
    if (outer.category() != .lambda) return false;

    const parent = outer.parent() orelse return false;

    return std.meta.eql(parent.span(), options.node.span());
}

fn returns_a_composite(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    switch (context.front.language) {
        .go, .odin => return false,
        .css, .javascript, .markup, .python, .rust, .typescript, .zig => {},
    }

    var values = statement.children();

    assert(statement.category() == .@"return");

    for (0..values.remaining) |_| {
        const value = values.next() orelse break;

        assert(value.index() > statement.index());

        if (is_a_function(value)) return true;

        const tokens = sequence_value(context, without_comments(context.tokens_in(value.span())));
        if (spells_a_composite(context, tokens)) return true;
    }

    return returns_a_bare_tuple(context, statement);
}

fn is_a_function(value: View) bool {
    assert(value.index() < value.node_count());

    return switch (value.category()) {
        .function, .lambda => true,
        else => false,
    };
}

fn precedes_a_tagged_value(value: View) bool {
    assert(value.index() < value.node_count());

    return switch (value) {
        .odin => |held| held.kind() == .tag and OdinResolver.tagged_by(held) != null,
        .go, .javascript, .python, .rust, .zig => false,
    };
}

fn returns_a_bare_tuple(context: *const Context, statement: View) bool {
    assert(statement.category() == .@"return");

    if (context.front.language != .python) return false;

    const tokens = without_comments(context.tokens_in(statement.span()));
    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return true;
    }

    return false;
}

fn spells_a_composite(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var inner = tokens;

    for (0..group_depth_max) |_| {
        const value = without_comments(without_trailing_cast(context, inner));
        if (value.len == 0) return true;
        if (spells_a_literal(context, value)) return true;
        if (spells_a_tuple(context, value)) return true;
        if (spells_a_generator(context, value)) return true;
        if (!spells_a_group(value)) return false;

        inner = without_comments(value[1 .. value.len - 1]);
    }

    return false;
}

fn without_trailing_cast(context: *const Context, tokens: []const Token) []const Token {
    assert(tokens.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .typescript) return tokens;

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;

        const previous = significant_previous(tokens, index) orelse continue;
        if (tokens[previous].is_punctuation(.dot)) continue;
        if (casts(context, context.text(token))) return tokens[0..index];
    }

    return tokens;
}

fn spells_a_literal(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= context.tokens.len);

    if (spells_a_zig_literal(context, tokens)) return true;
    if (!scan.word_in(&composite_openers, context.text(tokens[0]))) return false;

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.closes_a_group_or_block()) return index + 1 == tokens.len;
    }

    return true;
}

fn spells_a_zig_literal(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= context.tokens.len);

    if (context.front.language != .zig) return false;
    if (tokens.len < 2) return false;
    if (tokens[tokens.len - 1].kind != .block_end) return false;

    var depth: u32 = 0;
    var cursor = tokens.len - 1;
    var found: ?usize = null;

    for (0..tokens.len) |_| {
        if (tokens[cursor].kind == .block_end) depth += 1;

        if (tokens[cursor].kind == .block_start) {
            if (depth == 1) {
                found = cursor;

                break;
            }

            depth -= 1;
        }

        if (cursor == 0) break;

        cursor -= 1;
    }

    const open = found orelse return false;
    if (open == 0) return true;
    if (open == 1) {
        if (tokens[0].is_punctuation(.dot)) return true;
    }

    return spells_a_zig_type_prefix(tokens[0..open]);
}

fn spells_a_zig_type_prefix(prefix: []const Token) bool {
    assert(prefix.len > 0);
    assert(prefix.len <= std.math.maxInt(u32));

    if (prefix[prefix.len - 1].kind != .identifier) return false;

    var depth: u32 = 0;

    for (prefix) |token| {
        if (token.is_punctuation(.bracket_open)) {
            depth += 1;

            continue;
        }

        if (token.is_punctuation(.bracket_close)) {
            if (depth == 0) return false;

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .identifier) continue;
        if (token.is_punctuation(.dot)) continue;
        return false;
    }

    return depth == 0;
}

fn spells_a_generator(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= context.tokens.len);

    if (context.front.language != .python) return false;
    if (!spells_a_group(tokens)) return false;

    var depth: u32 = 0;

    for (tokens[1 .. tokens.len - 1]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_keyword(.loop)) return true;
    }

    return false;
}

fn sequence_value(context: *const Context, tokens: []const Token) []const Token {
    assert(tokens.len <= context.tokens.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        .css, .go, .markup, .odin, .python, .rust, .zig => return tokens,
    }

    if (!spells_a_group(tokens)) return tokens;

    var depth: u32 = 0;
    var start: usize = 0;

    for (tokens[1 .. tokens.len - 1], 1..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) start = index + 1;
    }

    if (start == 0) return tokens;

    assert(start < tokens.len);

    return tokens[start .. tokens.len - 1];
}

pub fn returned_value(context: *const Context, tokens: []const Token) []const Token {
    assert(tokens.len <= context.tokens.len);

    var current = sequence_value(context, without_comments(tokens));

    for (0..group_depth_max) |_| {
        if (current.len == 0) break;
        if (spells_a_tuple(context, current)) break;

        const inner = zig_coerced_operand(context, unwrap_token_parens(current));
        if (inner.len == current.len) break;

        current = inner;
    }

    assert(current.len <= tokens.len);

    return rust_wrapped_name(context, current) orelse current;
}

fn rust_wrapped_name(context: *const Context, tokens: []const Token) ?[]const Token {
    assert(tokens.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .rust) return null;

    var current = tokens;

    for (0..group_depth_max) |_| {
        if (current.len == 1) break;

        current = unwrap_token_parens(rust_payload(context, current) orelse return null);
    }

    if (current.len != 1) return null;
    if (current[0].kind != .identifier) return null;
    return current;
}

fn rust_payload(context: *const Context, tokens: []const Token) ?[]const Token {
    assert(context.front.language == .rust);

    if (tokens.len < 4) return null;
    if (!tokens[tokens.len - 1].is_punctuation(.paren_close)) return null;

    const opener = group_opener(tokens, tokens.len - 1) orelse return null;
    const first = context.lexer_index_at(tokens[0].offset) orelse return null;
    const open = context.lexer_index_at(tokens[opener].offset) orelse return null;
    const start = rust_paths.path_start(context, .{ .first = first, .open = open }) orelse
        return null;
    if (start != first) return null;

    const previous = significant_previous(tokens, opener) orelse return null;
    const callee = if (tokens[previous].is_punctuation(.greater))
        generic_callee_index(context, tokens, previous) orelse return null
    else
        previous;

    if (!scan.word_in(&rust_transparent_wrappers, context.text(tokens[callee]))) return null;

    const inner = without_comments(tokens[opener + 1 .. tokens.len - 1]);
    if (inner.len == 0) return null;
    if (!inner[inner.len - 1].is_punctuation(.comma)) return inner;
    return without_comments(inner[0 .. inner.len - 1]);
}

fn zig_coerced_operand(context: *const Context, tokens: []const Token) []const Token {
    assert(tokens.len <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return tokens;
    if (tokens.len < 4) return tokens;
    if (!scan.word_in(&zig_non_failing_casts, context.text(tokens[0]))) return tokens;
    if (!tokens[1].is_punctuation(.paren_open)) return tokens;

    const close = matching_paren_close(tokens, 1) orelse return tokens;
    if (close + 1 != tokens.len) return tokens;

    const start = if (leading_type_comma(tokens, 0)) |comma| comma + 1 else 2;
    const operand = without_comments(tokens[start..close]);

    return if (operand.len > 0) operand else tokens;
}

fn spells_a_group(tokens: []const Token) bool {
    if (tokens.len < 2) return false;
    if (!tokens[0].is_punctuation(.paren_open)) return false;
    if (!tokens[tokens.len - 1].is_punctuation(.paren_close)) return false;

    const opener = group_opener(tokens, tokens.len - 1) orelse return false;

    return opener == 0;
}

fn spells_a_tuple(context: *const Context, tokens: []const Token) bool {
    switch (context.front.language) {
        .javascript, .typescript => return false,
        .css, .go, .markup, .odin, .python, .rust, .zig => {},
    }

    if (tokens.len < 2) return false;
    if (!tokens[0].is_punctuation(.paren_open)) return false;
    if (!tokens[tokens.len - 1].is_punctuation(.paren_close)) return false;

    var depth: u32 = 0;

    for (tokens[0 .. tokens.len - 1]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;

        if (token.closes_a_group_or_block()) {
            if (depth <= 1) return false;

            depth -= 1;
        }

        if (depth == 1) {
            if (token.is_punctuation(.comma)) return true;
        }
    }

    assert(depth >= 1);

    return false;
}

fn returns_a_closure(context: *const Context, statement: View) bool {
    assert(statement.category() == .@"return");

    const outer = statement.enclosing_function() orelse return false;
    if (outer.category() != .lambda) return false;
    if (support.bound_name_of(context, outer) != null) return false;

    assert(outer.index() < statement.index());

    return outer.ancestor_of(.@"return") != null;
}

fn return_should_report(
    context: *const Context,
    options: *const struct {
        block: View,
        slots: *const ResultSlots,
        spelled: []const u8,
        statement: View,
    },
) bool {
    assert(options.block.category() == .block);
    assert(options.statement.category() == .@"return");

    var values = options.statement.children();
    if (values.remaining == 0) {
        return bare_return_should_report(context, options.slots, &.{
            .block = options.block,
            .statement = options.statement,
        });
    }

    var count: u32 = 0;
    var erroneous_last = false;
    var flagged_last = false;

    for (0..values.remaining) |_| {
        const value = values.next() orelse break;
        if (precedes_a_tagged_value(value)) continue;

        count += 1;
        erroneous_last = false;
        flagged_last = false;

        if (is_a_function(value)) continue;

        const tokens = returned_value(context, context.tokens_in(value.span()));

        erroneous_last = names_an_error(context, tokens);

        if (erroneous_last) {
            if (context.conventions.returns_are_spelled) {
                const write_offset = computed_write_offset(
                    context,
                    .{ .block = options.block, .site = options.statement },
                    tokens,
                );

                erroneous_last = write_offset == null;
            }
        }

        flagged_last = names_a_success_flag(context, tokens);
    }

    if (return_is_fallible_exempt(context, &.{
        .count = count,
        .erroneous_last = erroneous_last,
        .flagged_last = flagged_last,
        .slots = options.slots,
        .spelled = options.spelled,
    })) return false;

    return explicit_return_has_unasserted(context, options.slots, &.{
        .block = options.block,
        .statement = options.statement,
    });
}

fn return_is_fallible_exempt(
    context: *const Context,
    options: *const struct {
        count: u32,
        erroneous_last: bool,
        flagged_last: bool,
        slots: *const ResultSlots,
        spelled: []const u8,
    },
) bool {
    assert(options.spelled.len <= context.source.len);
    assert(options.count > 0);

    if (options.count == 1) {
        if (!options.erroneous_last) return false;
        return can_carry_an_error(context, options.spelled);
    }

    if (options.erroneous_last) return true;
    if (options.flagged_last) return true;
    if (options.slots.count >= 2) return slots_carry_error(context, options.slots);
    return can_carry_an_error(context, options.spelled);
}

fn slots_carry_error(context: *const Context, slots: *const ResultSlots) bool {
    assert(slots.count >= 2);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (slots.slice()) |slot| {
        if (slot.type_text.len == 0) continue;
        if (can_carry_an_error(context, slot.type_text)) return true;
    }

    return false;
}

fn bare_return_should_report(
    context: *const Context,
    slots: *const ResultSlots,
    options: *const struct { block: View, statement: View },
) bool {
    assert(options.block.category() == .block);
    assert(options.statement.category() == .@"return");

    if (!slots.has_named()) return false;

    if (slots.count >= 2) {
        if (slots_carry_error(context, slots)) return false;
        if (slots.ok_last()) return false;
    }

    const site = options.statement.span();

    for (slots.slice()) |slot| {
        const slot_name = slot.name orelse continue;

        if (slot.type_text.len > 0) {
            if (!slot.is_a_number) continue;
        }

        const write_offset = computed_write_offset_for_name(
            context,
            .{ .block = options.block, .site_offset = site.offset, .target = site },
            slot_name,
        ) orelse continue;

        const window: AssertWindow = .{ .after = write_offset, .before = site.offset };
        const path = single_path(slot_name);

        if (is_path_checked(context, options.block, &path, window)) continue;
        if (bounded_by_a_loop(context, options.statement, slot_name)) continue;
        if (asserted_or_guarded_before_name(context, options.statement, slot_name)) continue;

        return true;
    }

    return false;
}

fn explicit_return_has_unasserted(
    context: *const Context,
    slots: *const ResultSlots,
    options: *const struct { block: View, statement: View },
) bool {
    assert(options.block.category() == .block);
    assert(options.statement.category() == .@"return");

    var values = options.statement.children();
    var ordinal: u32 = 0;

    for (0..values.remaining) |_| {
        const value = values.next() orelse break;
        if (precedes_a_tagged_value(value)) continue;

        const slot_index = ordinal;

        ordinal += 1;

        if (is_a_function(value)) continue;

        if (slot_index < slots.count) {
            const slot = &slots.items[slot_index];

            if (slot.type_text.len > 0) {
                if (!slot.is_a_number) continue;
            }
        }

        const tokens = returned_value(context, context.tokens_in(value.span()));
        if (tokens.len == 0) continue;
        if (is_literal_tokens(context, tokens)) continue;
        if (spells_a_composite(context, tokens)) continue;

        const expression_computed = is_computed(context, tokens);

        const write_offset: ?u32 = if (expression_computed)
            null
        else
            computed_write_offset(
                context,
                .{ .block = options.block, .site = options.statement },
                tokens,
            );

        if (!expression_computed) {
            if (write_offset == null) continue;
        }

        const window: AssertWindow = .{
            .after = write_offset,
            .before = options.statement.span().offset,
        };

        if (value_is_checked(
            context,
            .{ .block = options.block, .site = options.statement },
            tokens,
            expression_computed,
            window,
        )) continue;

        if (asserted_or_guarded_before_value(context, options.statement, tokens)) continue;

        return true;
    }

    return false;
}

fn value_is_checked(
    context: *const Context,
    options: BlockSite,
    tokens: []const Token,
    expression_computed: bool,
    window: AssertWindow,
) bool {
    assert(options.block.category() == .block);
    assert(tokens.len > 0);
    assert(window.before == options.site.span().offset);

    if (!expression_computed) {
        if (tokens.len == 1) {
            if (tokens[0].kind == .identifier) {
                const name = context.text(tokens[0]);
                const path = single_path(name);

                if (is_path_checked(context, options.block, &path, window)) return true;
                if (bounded_by_a_loop(context, options.site, name)) return true;

                return assert_return_value_declared.restates_a_bound(
                    context,
                    options,
                    tokens[0],
                    window.after orelse return false,
                );
            }
        }

        return false;
    }

    return restates_a_bound(context, options, tokens, window);
}

pub fn restates_a_bound(
    context: *const Context,
    options: BlockSite,
    value: []const Token,
    window: AssertWindow,
) bool {
    assert(options.block.category() == .block);
    assert(value.len <= context.tokens.len);
    assert(window.before <= context.source.len);

    var core: [step_core_max]Token = undefined;
    var count: u32 = 0;
    const bare = without_comments(value);

    for (bare, 0..) |token, index| {
        if (!Token.is_significant(token.kind)) continue;

        const previous = significant_previous(bare, index);
        const dotted = if (previous) |at| bare[at].is_punctuation(.dot) else false;

        if (token.is_punctuation(.paren_open)) continue;
        if (token.is_punctuation(.paren_close)) continue;
        if (token.is_punctuation(.comma)) continue;

        if (!dotted) {
            const text = context.text(token);
            if (casts(context, text)) continue;
            if (support.is_primitive_type(context, text)) continue;
            if (number_types.converts(context, token)) continue;
        }

        if (count == step_core_max) return false;

        core[count] = token;
        count += 1;
    }

    assert(count <= step_core_max);

    const parsed = stepped_path(context, core[0..count]) orelse return false;

    assert(parsed.path.count > 0);

    var check_window = window;

    if (check_window.after == null) {
        check_window.after = latest_write_offset(context, options, &parsed.path);
    }

    if (is_path_checked(context, options.block, &parsed.path, check_window)) return true;
    if (parsed.stepped) return false;
    if (parsed.path.count > 1) return false;
    return bounded_by_a_loop(context, options.site, parsed.path.segments[0]);
}

fn latest_write_offset(context: *const Context, options: BlockSite, path: *const Path) ?u32 {
    assert(options.block.category() == .block);
    assert(path.count > 0);

    const outer = options.block.span();
    const target = options.site.span();
    const owner = context.function_at(target.offset);
    const name = path.segments[0];

    const stepped = latest_operator_step(
        context,
        .{ .block = options.block, .site_offset = target.offset, .target = target },
        name,
    );

    const extent = Extent.of(outer).clipped(.{ .before = target.offset });
    var writes = context.uses().writes(context, name, extent);

    for (0..writes.remaining()) |_| {
        const node = context.view(writes.next_last() orelse break);
        if (node.index() <= options.block.index()) continue;
        if (!covers(.{ .inner = node.span(), .outer = outer })) continue;

        const node_owner = context.function_at(node.span().offset);
        if (!same_function(&.{ .left = owner, .right = node_owner })) continue;

        const declares = if (write_to_name(context, node, name)) |write|
            write.declares
        else if (writes_path(context, node, path))
            false
        else
            continue;

        if (!write_reaches_site(
            context,
            .{ .block = options.block, .node = node, .target = target },
            &.{ .declares = declares, .name = name },
        )) continue;

        if (leaves_before_site(context, node, target)) continue;
        return @max(stepped orelse 0, node.span().offset);
    }

    return stepped;
}

pub fn written_tokens(context: *const Context, node: View) []const Token {
    assert(node.category() == .assignment);
    assert(node.span().end() <= context.source.len);

    const tokens = without_comments(context.tokens_in(node.span()));
    const end = find_top_level_write(context, tokens) orelse return tokens;

    return tokens[0..end];
}

fn writes_path(context: *const Context, node: View, path: *const Path) bool {
    assert(node.span().end() <= context.source.len);
    assert(path.count > 0);

    if (node.category() != .assignment) return false;

    const tokens = without_comments(context.tokens_in(node.span()));
    const end = find_top_level_write(context, tokens) orelse return false;
    var start: usize = 0;

    for (tokens[0 .. end + 1], 0..) |token, index| {
        if (index < end) {
            if (!token.is_punctuation(.comma)) continue;
        }

        const written = without_comments(tokens[start..index]);

        start = index + 1;

        if (written.len > step_core_max) continue;

        const parsed = parse_path(context, written) orelse continue;
        if (path_covers(.{ .read = path, .written = &parsed })) return true;
    }

    return false;
}

fn find_top_level_write(context: *const Context, tokens: []const Token) ?usize {
    assert(tokens.len <= context.tokens.len);

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.assign)) return index;
        if (assigns_by_operator(context, token)) return index;
    }

    assert(depth <= tokens.len);

    return null;
}

fn path_covers(options: struct { read: *const Path, written: *const Path }) bool {
    assert(options.written.count > 0);
    assert(options.read.count > 0);

    if (options.written.count > options.read.count) return false;

    const segment_count = options.written.count;
    const written = options.written.segments[0..segment_count];
    const read = options.read.segments[0..segment_count];

    for (written, read) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }

    return true;
}

fn leaves_before_site(context: *const Context, node: View, target: Span) bool {
    assert(node.span().end() <= context.source.len);
    assert(target.end() <= context.source.len);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining) |_| {
        const held = ancestors.next() orelse return false;
        if (covers(.{ .inner = target, .outer = held.span() })) return false;
        if (held.category() != .block) continue;

        const last = held.children().last() orelse continue;
        if (last.category() == .@"return") return true;

        const tokens = without_comments(context.tokens_in(last.span()));
        if (tokens.len == 0) continue;
        if (scan.word_in(&leaving_words, context.text(tokens[0]))) return true;
    }

    return false;
}

fn stepped_path(context: *const Context, core: []const Token) ?SteppedPath {
    assert(core.len <= step_core_max);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (parse_path(context, core)) |path| return .{ .path = path, .stepped = false };
    if (core.len < 3) return null;

    if (core[core.len - 1].kind == .number) {
        if (scan.word_in(&step_operators, context.text(core[core.len - 2]))) {
            if (parse_path(context, core[0 .. core.len - 2])) |path| {
                return .{ .path = path, .stepped = true };
            }
        }
    }

    if (core[0].kind != .number) return null;
    if (!std.mem.eql(u8, context.text(core[1]), "+")) return null;

    const path = parse_path(context, core[2..]) orelse return null;

    return .{ .path = path, .stepped = true };
}

pub fn parse_path(context: *const Context, tokens: []const Token) ?Path {
    assert(tokens.len <= step_core_max);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (tokens.len == 0) return null;
    if (tokens.len % 2 == 0) return null;

    var result: Path = .{ .count = 0, .segments = undefined };

    for (tokens, 0..) |token, index| {
        if (index % 2 == 1) {
            if (!token.is_punctuation(.dot)) return null;

            continue;
        }

        if (token.kind != .identifier) return null;

        const text = context.text(token);
        if (scan.word_in(&literals, text)) return null;
        if (result.count == path_segment_count_max) return null;

        result.segments[result.count] = text;
        result.count += 1;
    }

    assert(result.count > 0);
    assert(result.count <= path_segment_count_max);

    return result;
}

fn bounded_by_a_loop(context: *const Context, site: View, name: []const u8) bool {
    assert(site.span().end() <= context.source.len);
    assert(name.len > 0);

    var ancestors = site.ancestors();

    for (0..ancestors.remaining) |_| {
        const held = ancestors.next() orelse break;

        switch (held.category()) {
            .function, .lambda => return false,
            .loop => {},
            else => continue,
        }

        const body = held.child_first_of(.block) orelse held.children().last() orelse continue;
        const start = held.span().offset;
        const end = body.span().offset;

        assert(start <= end);

        if (scan.find_word(&.{ .haystack = context.source[start..end], .name = name })) return true;
    }

    return false;
}

fn can_carry_an_error(context: *const Context, spelled: []const u8) bool {
    assert(spelled.len <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (spelled.len == 0) return true;

    return switch (context.front.language) {
        .zig => std.mem.findScalar(u8, spelled, '!') != null,
        .rust => scan.find(&.{ .haystack = spelled, .needle = "Result" }) != null,
        .go => scan.find(&.{ .haystack = spelled, .needle = "error" }) != null,
        .odin => scan.find(&.{ .haystack = spelled, .needle = "Error" }) != null or
            scan.find(&.{ .haystack = spelled, .needle = "Err" }) != null,
        .python, .typescript => scan.find(&.{ .haystack = spelled, .needle = "Error" }) != null or
            scan.find(&.{ .haystack = spelled, .needle = "Exception" }) != null,
        .css, .javascript, .markup => true,
    };
}

fn computed_write_offset(
    context: *const Context,
    options: struct { block: View, site: View },
    value: []const Token,
) ?u32 {
    assert(options.block.span().end() <= context.source.len);
    assert(value.len <= context.tokens.len);

    const bare = without_comments(value);
    if (bare.len != 1) return null;
    if (bare[0].kind != .identifier) return null;

    const returned = bare[0];

    return computed_write_offset_for_name(
        context,
        .{
            .block = options.block,
            .site_offset = returned.offset,
            .target = options.site.span(),
        },
        context.text(returned),
    );
}

fn computed_write_offset_for_name(
    context: *const Context,
    options: WriteSite,
    name: []const u8,
) ?u32 {
    assert(options.block.span().end() <= context.source.len);
    assert(name.len > 0);

    if (context.front.language == .odin) {
        if (odin_local_is_hash_mix(context, options, name)) return null;
    }

    const outer = options.block.span();
    const owner = context.function_at(options.target.offset);

    var computed_offset = latest_operator_step(
        context,
        .{ .block = options.block, .site_offset = options.site_offset, .target = options.target },
        name,
    );
    var cleared_offset: ?u32 = null;
    const extent = Extent.of(outer).clipped(.{ .before = options.site_offset });
    var writes = context.uses().writes(context, name, extent);

    for (0..writes.remaining()) |_| {
        const node = context.view(writes.next_last() orelse break);
        const decided_offset = @max(cleared_offset orelse 0, computed_offset orelse 0);
        if (node.span().offset < decided_offset) break;
        if (node.index() <= options.block.index()) continue;
        if (!covers(.{ .inner = node.span(), .outer = outer })) continue;

        const node_owner = context.function_at(node.span().offset);
        if (!same_function(&.{ .left = owner, .right = node_owner })) continue;

        const write = write_to_name(context, node, name) orelse continue;

        if (!write_reaches_site(
            context,
            .{ .block = options.block, .node = node, .target = options.target },
            &.{ .declares = write.declares, .name = name },
        )) continue;

        if (write.computed) {
            computed_offset = @max(computed_offset orelse 0, write.offset);
        } else if (write.exempt_mix) {} else if (executes_before_site(
            &.{ .block = options.block, .node = node },
            options.target,
        )) {
            cleared_offset = @max(cleared_offset orelse 0, write.offset);
        } else {}
    }

    const computed = computed_offset orelse return null;

    if (cleared_offset) |cleared| {
        if (computed <= cleared) return null;
    }

    return computed;
}

fn odin_local_is_hash_mix(
    context: *const Context,
    options: WriteSite,
    name: []const u8,
) bool {
    assert(context.front.language == .odin);
    assert(options.block.category() == .block);
    assert(name.len > 0);

    var state: OdinHashState = .{};

    odin_local_hash_writes(context, options, name, &state);
    odin_local_hash_steps(context, options, name, &state);

    if (state.disallowed_offset) |disallowed| {
        if (state.disallowed_cleared) |cleared| {
            if (disallowed > cleared) return false;
        } else {
            return false;
        }
    }

    const mixed = state.mix_offset orelse return false;
    if (state.mix_cleared) |cleared| return mixed > cleared;
    return true;
}

fn odin_local_hash_writes(
    context: *const Context,
    options: WriteSite,
    name: []const u8,
    state: *OdinHashState,
) void {
    assert(context.front.language == .odin);
    assert(options.block.category() == .block);
    assert(name.len > 0);

    const outer = options.block.span();
    const owner = context.function_at(options.target.offset);
    const extent = Extent.of(outer).clipped(.{ .before = options.site_offset });
    var writes = context.uses().writes(context, name, extent);

    for (0..writes.remaining()) |_| {
        const node = context.view(writes.next_last() orelse break);
        if (node.index() <= options.block.index()) continue;
        if (!covers(.{ .inner = node.span(), .outer = outer })) continue;
        if (node.span().offset >= options.site_offset) continue;

        const node_owner = context.function_at(node.span().offset);
        if (!same_function(&.{ .left = owner, .right = node_owner })) continue;

        const rhs = odin_write_rhs(context, node, name) orelse continue;

        if (!write_reaches_site(
            context,
            .{ .block = options.block, .node = node, .target = options.target },
            &.{ .declares = rhs.declares, .name = name },
        )) continue;

        const unconditional = executes_before_site(
            &.{ .block = options.block, .node = node },
            options.target,
        );
        const reads_self = assert_return_value_languages.tokens_mention_identifier(
            context,
            rhs.tokens,
            name,
        );
        const overwrites = unconditional and !reads_self;

        switch (assert_return_value_languages.odin_expression_mix_kind(context, rhs.tokens)) {
            .disallowed => {
                state.disallowed_offset = @max(state.disallowed_offset orelse 0, rhs.offset);
            },
            .mix => {
                state.mix_offset = @max(state.mix_offset orelse 0, rhs.offset);

                if (overwrites) {
                    state.disallowed_cleared = @max(
                        state.disallowed_cleared orelse 0,
                        rhs.offset,
                    );
                }
            },
            .wrapping => if (overwrites) {
                state.mix_cleared = @max(state.mix_cleared orelse 0, rhs.offset);
            },
            .none => if (unconditional) {
                state.disallowed_cleared = @max(state.disallowed_cleared orelse 0, rhs.offset);
                state.mix_cleared = @max(state.mix_cleared orelse 0, rhs.offset);
            },
        }
    }
}

fn odin_local_hash_steps(
    context: *const Context,
    options: WriteSite,
    name: []const u8,
    state: *OdinHashState,
) void {
    assert(context.front.language == .odin);
    assert(options.block.category() == .block);
    assert(name.len > 0);

    const outer = options.block.span();
    const tokens = context.tokens_in(outer);
    const first = context.lexer_index_from(outer.offset);
    const owner = context.function_at(options.target.offset);
    const extent = Extent.of(outer).clipped(.{ .before = options.site_offset });
    var steps = context.uses().steps(context, name, extent);

    for (0..steps.remaining()) |_| {
        const index = (steps.next_last() orelse break) - first;
        const token = tokens[index];
        if (token.offset >= options.site_offset) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const token_owner = context.function_at(token.offset);
        if (!same_function(&.{ .left = owner, .right = token_owner })) continue;

        if (index > 0) {
            if (tokens[index - 1].is_punctuation(.dot)) continue;
        }

        if (index + 1 >= tokens.len) continue;
        if (!assigns_by_operator(context, tokens[index + 1])) continue;

        if (shadowed_at_offset(
            context,
            .{ .block = options.block, .target = options.target },
            token.offset,
            name,
        )) continue;

        const op_text = context.text(tokens[index + 1]);
        const rhs_end = compound_rhs_end(tokens, index + 2, true);
        const rhs = without_comments(tokens[index + 2 .. rhs_end]);

        switch (assert_return_value_languages.odin_compound_mix_kind(context, op_text, rhs)) {
            .disallowed => {
                state.disallowed_offset = @max(state.disallowed_offset orelse 0, token.offset);
            },
            .mix => state.mix_offset = @max(state.mix_offset orelse 0, token.offset),
            .wrapping, .none => {},
        }
    }
}

fn odin_write_rhs(context: *const Context, node: View, name: []const u8) ?ZigWriteRhs {
    assert(context.front.language == .odin);
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    if (node.as_declaration()) |declaration| {
        if (!binds(context, declaration, name)) return null;

        const held = declaration.value() orelse return null;

        return .{
            .declares = true,
            .offset = declaration.view.span().offset,
            .tokens = without_comments(context.tokens_in(held.span())),
        };
    }

    if (node.category() != .assignment) return null;

    const tokens = trim_semicolon(without_comments(context.tokens_in(node.span())));
    const equals = find_top_level_assign(tokens) orelse return null;
    const lhs = tokens[0..equals];
    const rhs = tokens[equals + 1 ..];
    if (lhs.len == 0) return null;
    if (rhs.len == 0) return null;

    const slot = lhs_identifier_slot(context, lhs, name) orelse return null;
    const picked = if (slot.multiple) comma_element(rhs, slot.index) else rhs;

    return .{
        .declares = false,
        .offset = node.span().offset,
        .tokens = without_comments(picked),
    };
}

pub fn write_to_name(context: *const Context, node: View, name: []const u8) ?Write {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    if (node == .zig) {
        if (node.zig.kind() == .assign_destructure) {
            return zig_destructure_write(context, node.zig, name);
        }
    }

    if (node == .python) {
        if (node.python.as_assign()) |assign| {
            if (assign.kind() == .aug_assign) return null;
            return python_assign_write(context, assign, name);
        }

        if (node.python.kind() == .named_expr) return walrus_write(context, node, name);
        return null;
    }

    if (node.as_declaration()) |declaration| return declaration_write(context, declaration, name);
    if (node.category() == .assignment) return assignment_write(context, node, name);
    return null;
}

fn zig_destructure_write(context: *const Context, node: ZigView, name: []const u8) ?Write {
    assert(node.kind() == .assign_destructure);
    assert(name.len > 0);

    const held = zig_destructure_rhs(context, node, name) orelse return null;

    return .{
        .computed = is_computed_tokens(context, held.tokens),
        .declares = held.declares,
        .exempt_mix = is_zig_exempt_mix_tokens(context, held.tokens),
        .offset = held.offset,
        .value = held.tokens,
    };
}

fn zig_destructure_slot_match(context: *const Context, child: ZigView, name: []const u8) ?bool {
    assert(child.span().end() <= context.source.len);
    assert(name.len > 0);

    if (child.kind() == .var_decl) {
        const declaration = child.as_declaration() orelse return null;
        const token = declaration.name_token() orelse return null;
        if (std.mem.eql(u8, context.front_text(token), name)) return true;
        return null;
    }

    if (child.kind() == .identifier_node) {
        if (std.mem.eql(u8, context.span_text(child.span()), name)) return false;
    }

    return null;
}

fn zig_destructure_value_span(rhs: ZigView, slot: u32) Span {
    assert(rhs.index() < rhs.tree.count());
    assert(slot < rhs.index());

    switch (rhs.kind()) {
        .array_init_dot, .struct_init_dot => {},
        else => return rhs.span(),
    }

    var elements = rhs.children();
    var ordinal: u32 = 0;

    for (0..elements.remaining) |_| {
        const element = elements.next() orelse break;
        if (ordinal == slot) return element.span();

        ordinal += 1;
    }

    return rhs.span();
}

fn python_assign_write(context: *const Context, assign: PythonAssign, name: []const u8) ?Write {
    assert(assign.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const rhs = assign.value() orelse return null;

    if (assign.kind() == .ann_assign) {
        const target = assign.view.child_first() orelse return null;
        const binding = python_target_binding(context, .{ .target = target, .value = rhs }, name);
        const value = python_binding_tokens(context, binding orelse return null);

        return .{
            .computed = is_computed_tokens(context, value),
            .declares = true,
            .offset = assign.view.span().offset,
            .value = value,
        };
    }

    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        const target = targets.next() orelse break;
        const binding = python_target_binding(
            context,
            .{ .target = target, .value = rhs },
            name,
        ) orelse continue;

        const value = python_binding_tokens(context, binding);

        return .{
            .computed = is_computed_tokens(context, value),
            .declares = true,
            .offset = assign.view.span().offset,
            .value = value,
        };
    }

    return null;
}

fn python_target_binding(
    context: *const Context,
    root: PythonTarget,
    name: []const u8,
) ?PythonBinding {
    assert(root.target.span().end() <= context.source.len);
    assert(name.len > 0);

    var stack: [python_target_count_max]PythonTarget = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..python_target_count_max) |_| {
        if (count == 0) return null;

        count -= 1;

        const value = stack[count].value;
        const target = python_unwrap_parens(stack[count].target);

        switch (target.kind()) {
            .name_node => {
                if (!std.mem.eql(u8, context.span_text(target.span()), name)) continue;
                return .{ .value = value };
            },
            .starred => {
                const collected = target.child_first() orelse continue;
                if (!std.mem.eql(u8, context.span_text(collected.span()), name)) continue;
                return .collected;
            },
            .list, .tuple => {},
            else => continue,
        }

        const child_count = target.children().count();
        if (count + child_count > stack.len) return null;

        python_targets_push(&.{ .target = target, .value = value }, stack[count..][0..child_count]);

        count += child_count;
    }

    return null;
}

fn python_targets_push(
    options: *const struct { target: PythonView, value: PythonView },
    slots: []PythonTarget,
) void {
    assert(slots.len == options.target.children().count());
    assert(options.value.span().length > 0);

    var children = options.target.children();
    var from_end = false;

    for (0..slots.len) |ordinal| {
        const child = children.next() orelse unreachable;
        if (python_unwrap_parens(child).kind() == .starred) from_end = true;

        slots[slots.len - 1 - ordinal] = .{
            .target = child,
            .value = python_slot_value(options.value, .{
                .count = @intCast(slots.len),
                .from_end = from_end,
                .ordinal = @intCast(ordinal),
            }),
        };
    }
}

fn python_slot_value(
    raw_value: PythonView,
    options: struct { count: u32, from_end: bool, ordinal: u32 },
) PythonView {
    assert(options.ordinal < options.count);
    assert(raw_value.span().length > 0);

    const value = python_unwrap_parens(raw_value);

    switch (value.kind()) {
        .list, .tuple => {},
        else => return value,
    }

    if (python_has_starred(value)) return value;
    if (!options.from_end) return value.child_at(options.ordinal) orelse value;

    const held = value.children().count();
    const behind = options.count - options.ordinal;
    if (behind > held) return value;
    return value.child_at(held - behind) orelse value;
}

fn python_binding_tokens(context: *const Context, binding: PythonBinding) []const Token {
    assert(binding == .collected or binding.value.span().length > 0);

    const held = switch (binding) {
        .collected => return &.{},
        .value => |value| python_unwrap_parens(value),
    };

    assert(held.span().end() <= context.source.len);

    if (held.kind() == .lambda) return &.{};
    return without_comments(context.tokens_in(held.span()));
}

fn python_unwrap_parens(node: PythonView) PythonView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..group_depth_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= node.index());

    return current;
}

fn python_has_starred(node: PythonView) bool {
    assert(node.kind() == .tuple or node.kind() == .list);
    assert(node.index() < node.node_count());

    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .starred) return true;
    }

    return false;
}

fn walrus_write(context: *const Context, node: View, name: []const u8) ?Write {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = without_comments(context.tokens_in(node.span()));
    if (tokens.len < 3) return null;
    if (!std.mem.eql(u8, context.text(tokens[0]), name)) return null;
    if (!std.mem.eql(u8, context.text(tokens[1]), walrus_operator)) return null;

    assert(tokens[1].kind == .punctuation);

    return .{
        .computed = is_computed_tokens(context, tokens[2..]),
        .declares = true,
        .offset = node.span().offset,
        .value = tokens[2..],
    };
}

fn declaration_write(context: *const Context, declaration: Declaration, name: []const u8) ?Write {
    assert(declaration.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const raw = trim_semicolon(without_comments(context.tokens_in(declaration.view.span())));
    const binder = find_top_level_binder(raw);
    const limit = if (binder) |at| raw[at].offset else declaration.view.span().end();
    var names = declaration.names();
    var slot: ?u32 = null;
    var total: u32 = 0;

    for (0..names.remaining()) |_| {
        const position = names.next() orelse break;
        if (context.front_token(position).offset >= limit) continue;

        if (slot == null) {
            if (std.mem.eql(u8, context.front_text(position), name)) slot = total;
        }

        total += 1;
    }

    if (slot == null) return null;

    const held = declaration.value() orelse return null;

    if (total > 1) {
        if (binder) |at| {
            const picked = comma_element(raw[at + 1 ..], slot.?);
            const value = sequence_value(context, picked);

            return .{
                .computed = is_computed_tokens(context, value),
                .declares = true,
                .offset = declaration.view.span().offset,
                .value = value,
            };
        }
    }

    switch (held.category()) {
        .function, .lambda => return .{
            .computed = false,
            .declares = true,
            .offset = declaration.view.span().offset,
        },
        else => {},
    }

    const tokens = sequence_value(context, without_comments(context.tokens_in(held.span())));

    return .{
        .computed = is_computed_tokens(context, tokens),
        .declares = true,
        .exempt_mix = is_zig_exempt_mix_tokens(context, tokens),
        .offset = declaration.view.span().offset,
        .value = tokens,
    };
}

fn assignment_write(context: *const Context, node: View, name: []const u8) ?Write {
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = trim_semicolon(without_comments(context.tokens_in(node.span())));
    const equals = find_top_level_assign(tokens) orelse return null;
    const lhs = tokens[0..equals];
    const rhs = tokens[equals + 1 ..];
    if (lhs.len == 0) return null;
    if (rhs.len == 0) return null;

    const slot = lhs_identifier_slot(context, lhs, name) orelse return null;
    const picked = if (slot.multiple) comma_element(rhs, slot.index) else rhs;

    if (!slot.multiple) {
        if (node.children().last()) |last| {
            switch (last.category()) {
                .function, .lambda => return .{
                    .computed = false,
                    .declares = false,
                    .offset = node.span().offset,
                },
                else => {},
            }
        }
    }

    const value = sequence_value(context, picked);

    return .{
        .computed = is_computed_tokens(context, value),
        .declares = false,
        .exempt_mix = is_zig_exempt_mix_tokens(context, value),
        .offset = node.span().offset,
        .value = value,
    };
}

fn is_computed_tokens(context: *const Context, written: []const Token) bool {
    assert(written.len <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = returned_value(context, written);
    if (tokens.len == 0) return false;
    if (spells_a_composite(context, tokens)) return false;
    return is_computed(context, tokens);
}

fn is_zig_exempt_mix_tokens(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return false;
    if (tokens.len == 0) return false;
    if (spells_a_composite(context, tokens)) return false;
    return zig_simple_mix_kind(context, tokens, false) == .mix;
}

fn trim_semicolon(tokens: []const Token) []const Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var end = tokens.len;

    if (end > 0) {
        if (tokens[end - 1].is_punctuation(.semicolon)) end -= 1;
    }

    assert(end <= tokens.len);

    return tokens[0..end];
}

fn find_top_level_assign(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.assign)) return index;
    }

    assert(depth <= tokens.len);

    return null;
}

fn find_top_level_binder(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.assign_declare)) return index;
        if (token.is_punctuation(.assign)) return index;
    }

    assert(depth <= tokens.len);

    return null;
}

fn lhs_identifier_slot(
    context: *const Context,
    lhs: []const Token,
    name: []const u8,
) ?struct { index: u32, multiple: bool } {
    assert(lhs.len > 0);
    assert(name.len > 0);

    if (lhs.len == 1) {
        if (lhs[0].kind != .identifier) return null;
        if (!std.mem.eql(u8, context.text(lhs[0]), name)) return null;
        return .{ .index = 0, .multiple = false };
    }

    if (lhs.len % 2 == 0) return null;

    var found: ?u32 = null;

    for (lhs, 0..) |token, index| {
        if (index % 2 == 1) {
            if (!token.is_punctuation(.comma)) return null;

            continue;
        }

        if (token.kind != .identifier) return null;

        if (found == null) {
            if (std.mem.eql(u8, context.text(token), name)) found = @intCast(index / 2);
        }
    }

    const slot = found orelse return null;

    return .{ .index = slot, .multiple = true };
}

fn comma_element(tokens: []const Token, target: u32) []const Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var ordinal: u32 = 0;
    var start: usize = 0;
    var has_comma = false;

    for (tokens, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!token.is_punctuation(.comma)) continue;

        has_comma = true;

        if (ordinal == target) {
            assert(start <= index);

            return tokens[start..index];
        }

        ordinal += 1;
        start = index + 1;
    }

    assert(start <= tokens.len);

    if (!has_comma) return tokens;
    if (ordinal == target) return tokens[start..];
    return tokens;
}

fn write_reaches_site(
    context: *const Context,
    nodes: struct { block: View, node: View, target: Span },
    write: *const struct { declares: bool, name: []const u8 },
) bool {
    assert(nodes.block.category() == .block);
    assert(write.name.len > 0);

    if (context.conventions.bindings_outlive_blocks) return true;

    if (write.declares) {
        const scope = enclosing_scope(&.{ .block = nodes.block, .node = nodes.node });

        return covers(.{ .inner = nodes.target, .outer = scope.span() });
    }

    return !shadowed_at_offset(
        context,
        .{ .block = nodes.block, .target = nodes.target },
        nodes.node.span().offset,
        write.name,
    );
}

pub fn enclosing_scope(options: *const struct { block: View, node: View }) View {
    const block = options.block;
    const node = options.node;

    assert(node.index() > block.index());
    assert(block.category() == .block);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining) |_| {
        const held = ancestors.next() orelse break;
        if (held.index() == block.index()) return block;
        if (opens_a_scope(held)) return held;
    }

    return block;
}

fn opens_a_scope(node: View) bool {
    assert(node.index() < node.node_count());

    return switch (node.category()) {
        .block, .branch, .loop, .match => true,
        else => false,
    };
}

pub fn executes_before_site(
    options: *const struct { block: View, node: View },
    target: Span,
) bool {
    const block = options.block;
    const node = options.node;

    assert(node.index() > block.index());
    assert(block.category() == .block);
    assert(target.length <= block.span().length);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining) |_| {
        const held = ancestors.next() orelse break;
        if (held.index() == block.index()) return true;

        switch (held.category()) {
            .block, .branch, .except, .loop, .match, .@"try" => {
                if (!covers(.{ .inner = target, .outer = held.span() })) return false;
            },
            else => {},
        }
    }

    return true;
}

fn shadowed_at_offset(
    context: *const Context,
    options: struct { block: View, target: Span },
    offset: u32,
    name: []const u8,
) bool {
    assert(options.block.category() == .block);
    assert(offset <= context.source.len);
    assert(name.len > 0);

    if (context.conventions.bindings_outlive_blocks) return false;

    const outer = scope_outside_target(
        context,
        .{ .block = options.block, .target = options.target },
        offset,
    ) orelse return false;

    const owner = context.function_at(options.target.offset);
    const extent = Extent.of(outer.span()).clipped(.{ .before = offset });
    var declarations = context.uses().declarations(context, name, extent);

    for (0..declarations.remaining()) |_| {
        const held = context.view(declarations.next_last() orelse break);
        if (held.index() <= options.block.index()) continue;

        const held_owner = context.function_at(held.span().offset);
        if (!same_function(&.{ .left = owner, .right = held_owner })) continue;

        const declaration = held.as_declaration() orelse continue;
        if (!binds(context, declaration, name)) continue;

        const scope = enclosing_scope(&.{ .block = options.block, .node = held });
        if (!scope.span().contains(offset)) continue;
        if (!covers(.{ .inner = options.target, .outer = scope.span() })) return true;
    }

    return false;
}

fn scope_outside_target(
    context: *const Context,
    options: struct { block: View, target: Span },
    offset: u32,
) ?View {
    const block = options.block;
    const target = options.target;

    assert(block.category() == .block);
    assert(offset < std.math.maxInt(u32));
    assert(target.length > 0);

    var current = block.covering(.{ .length = 1, .offset = offset }) orelse return null;
    var found: ?View = null;

    for (0..current.index() + 1) |_| {
        if (current.index() <= block.index()) break;
        if (covers(.{ .inner = target, .outer = current.span() })) break;

        if (current.category() == .branch) {
            const first = context.branch_first(current);
            if (!covers(.{ .inner = target, .outer = first.span() })) current = first;
        }

        if (opens_a_scope(current)) found = current;

        current = current.parent() orelse break;
    }

    return found;
}

pub fn same_function(options: *const struct { left: ?View, right: ?View }) bool {
    const first = options.left orelse return options.right == null;
    const second = options.right orelse return false;

    assert(first.index() < first.node_count());
    assert(second.index() < second.node_count());

    return first.index() == second.index();
}

fn latest_operator_step(
    context: *const Context,
    options: struct { block: View, site_offset: u32, target: Span },
    name: []const u8,
) ?u32 {
    assert(options.block.span().end() <= context.source.len);
    assert(name.len > 0);

    const outer = options.block.span();
    const tokens = context.tokens_in(outer);
    const first = context.lexer_index_from(outer.offset);
    const owner = context.function_at(options.target.offset);
    const extent = Extent.of(outer).clipped(.{ .before = options.site_offset });
    var steps = context.uses().steps(context, name, extent);

    for (0..steps.remaining()) |_| {
        const position = steps.next_last() orelse break;
        const index = position - first;
        const token = tokens[index];
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const token_owner = context.function_at(token.offset);
        if (!same_function(&.{ .left = owner, .right = token_owner })) continue;

        var stepped = false;

        if (index > 0) {
            if (tokens[index - 1].is_punctuation(.dot)) continue;
            if (increments(context, tokens[index - 1])) stepped = true;
        }

        if (!stepped) {
            if (index + 1 < tokens.len) {
                if (increments(context, tokens[index + 1])) stepped = true;
                if (assigns_by_operator_at(context, tokens, index + 1)) stepped = true;
            }
        }

        if (!stepped) continue;
        if (shadowed_at_offset(
            context,
            .{ .block = options.block, .target = options.target },
            token.offset,
            name,
        )) continue;

        return token.offset;
    }

    return null;
}

fn assigns_by_operator_at(context: *const Context, tokens: []const Token, op_index: usize) bool {
    assert(op_index < tokens.len);
    assert(tokens.len <= context.tokens.len);

    const token = tokens[op_index];
    if (!assigns_by_operator(context, token)) return false;

    switch (context.front.language) {
        .python => return !python_appends_a_string(context, tokens, op_index),
        .zig => {},
        .css, .go, .javascript, .markup, .odin, .rust, .typescript => return true,
    }

    if (!scan.word_in(&zig_mix_compound_operators, context.text(token))) return true;

    const rhs_end = compound_rhs_end(tokens, op_index + 1, false);
    const rhs = without_comments(tokens[op_index + 1 .. rhs_end]);
    if (rhs.len == 0) return false;
    return zig_simple_mix_kind(context, rhs, true) == .checked;
}

fn python_appends_a_string(
    context: *const Context,
    tokens: []const Token,
    op_index: usize,
) bool {
    assert(context.front.language == .python);
    assert(op_index < tokens.len);

    if (!std.mem.eql(u8, context.text(tokens[op_index]), "+=")) return false;

    if (op_index > 0) {
        const target = tokens[op_index - 1 .. op_index];
        if (assert_return_value_strings.term_is_string_or_parameter(context, target)) return true;
    }

    const end = compound_rhs_end(tokens, op_index + 1, true);
    const appended = without_comments(tokens[op_index + 1 .. end]);
    if (appended.len == 0) return false;
    if (assert_return_value_strings.spells_a_string(context, appended)) return true;

    return assert_return_value_strings.term_is_string_or_parameter(context, appended);
}

fn compound_rhs_end(tokens: []const Token, start: usize, stop_at_newline: bool) usize {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, position| {
        if (token.closes_a_group_or_block()) {
            if (depth == 0) return position;

            depth -= 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (depth > 0) continue;

        if (stop_at_newline) {
            if (token.kind == .newline) return position;
        }

        if (token.is_punctuation(.semicolon)) return position;
        if (token.is_punctuation(.comma)) return position;
    }

    return tokens.len;
}

pub fn increments(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .punctuation) return false;

    const stepped = scan.word_in(&increment_operators, context.text(token));

    return switch (context.front.language) {
        .go, .javascript, .typescript => stepped,
        .css, .markup, .odin, .python, .rust, .zig => false,
    };
}

pub fn assigns_by_operator(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .punctuation) return false;

    const operator = context.text(token);

    assert(operator.len > 0);

    if (operator.len < 2) return false;
    if (operator[operator.len - 1] != '=') return false;

    const applied = operator[0 .. operator.len - 1];

    if (is_arithmetic(context, applied)) return true;
    return scan.word_in(&bitwise, applied);
}

pub fn binds(context: *const Context, declaration: Declaration, name: []const u8) bool {
    assert(declaration.view.span().end() <= context.source.len);

    const raw = trim_semicolon(without_comments(context.tokens_in(declaration.view.span())));

    const limit = if (find_top_level_binder(raw)) |at|
        raw[at].offset
    else
        declaration.view.span().end();

    var names = declaration.names();

    assert(name.len > 0);

    for (0..names.remaining()) |_| {
        const position = names.next() orelse return false;
        if (context.front_token(position).offset >= limit) continue;
        if (std.mem.eql(u8, context.front_text(position), name)) return true;
    }

    return false;
}

fn casts(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.grammar.cast_words) |word| {
        assert(word.len > 0);

        if (word[word.len - 1] == '*') {
            if (std.mem.startsWith(u8, text, word[0 .. word.len - 1])) return true;

            continue;
        }

        if (std.mem.eql(u8, text, word)) return true;
    }

    return false;
}

fn is_numeric(context: *const Context, spelled: []const u8) bool {
    assert(spelled.len > 0);
    assert(spelled.len <= context.source.len);

    if (context.front.language == .python) return is_python_numeric(context, spelled);
    if (context.front.language == .typescript) {
        return is_typescript_numeric_type(context, spelled, false);
    }

    return is_single_numeric(context, spelled);
}

fn is_single_numeric(context: *const Context, spelled: []const u8) bool {
    assert(spelled.len > 0);
    assert(spelled.len <= context.source.len);

    var text = peeled_type(context, spelled);

    for (0..alias_depth_max) |_| {
        if (names_a_number(context, text)) return true;

        const aliased = aliased_type(context, text) orelse return false;

        assert(aliased.len > 0);

        text = peeled_type(context, aliased);
    }

    return names_a_number(context, text);
}

pub fn is_typescript_numeric_type(
    context: *const Context,
    spelled: []const u8,
    peel_promise: bool,
) bool {
    assert(spelled.len > 0);
    assert(spelled.len <= context.source.len);

    const body = strip_return_marker(spelled);
    var stack: [python_type_stack_max]TypeItem = undefined;
    var count: u32 = 1;
    var numeric_seen = false;

    stack[0] = .{ .depth = 0, .text = body };

    for (0..python_type_steps_max) |_| {
        if (count == 0) return numeric_seen;

        count -= 1;

        const item = stack[count];
        const text = without_leading_bar(unwrap_parens_text(scan.trim_ascii(item.text)));
        if (text.len == 0) return false;
        if (scan.word_in(&typescript_null_names, text)) continue;

        if (has_top_level_char(text, '|')) {
            if (!push_split_members(&stack, &count, item.depth, text, '|')) return false;

            continue;
        }

        if (peel_promise) {
            if (assert_return_value_languages.typescript_unwrap_promise(text)) |inner| {
                if (count == python_type_stack_max) return false;

                stack[count] = .{ .depth = item.depth, .text = inner };
                count += 1;

                continue;
            }
        }

        if (names_a_number(context, text)) {
            numeric_seen = true;

            continue;
        }

        if (item.depth < alias_depth_max) {
            if (aliased_type(context, text)) |aliased| {
                if (count == python_type_stack_max) return false;

                stack[count] = .{ .depth = item.depth + 1, .text = aliased };
                count += 1;

                continue;
            }
        }

        return false;
    }

    return false;
}

fn without_leading_bar(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return text;
    if (text[0] != '|') return text;

    const rest = unwrap_parens_text(scan.trim_ascii(text[1..]));

    assert(rest.len < text.len);

    return rest;
}

fn is_python_numeric(context: *const Context, spelled: []const u8) bool {
    assert(spelled.len > 0);
    assert(spelled.len <= context.source.len);

    var stack: [python_type_stack_max]TypeItem = undefined;
    var count: u32 = 1;
    var numeric_seen = false;

    stack[0] = .{ .depth = 0, .text = strip_return_marker(spelled) };

    for (0..python_type_steps_max) |_| {
        if (count == 0) return numeric_seen;

        count -= 1;

        const item = stack[count];
        const text = unquote_and_unwrap(item.text);
        if (text.len == 0) return false;
        if (std.mem.eql(u8, text, "None")) continue;

        if (has_top_level_char(text, '|')) {
            if (!push_split_members(&stack, &count, item.depth, text, '|')) return false;

            continue;
        }

        if (bracket_open_of(text)) |open| {
            if (!push_python_generic(context, &stack, &count, item.depth, text, open)) {
                return false;
            }

            continue;
        }

        if (python_text_is_numeric_type(context, text)) {
            numeric_seen = true;

            continue;
        }

        if (item.depth < alias_depth_max) {
            if (aliased_type(context, text)) |aliased| {
                if (count == python_type_stack_max) return false;

                stack[count] = .{ .depth = item.depth + 1, .text = aliased };
                count += 1;

                continue;
            }
        }

        return false;
    }

    return false;
}

fn push_python_generic(
    context: *const Context,
    stack: *[python_type_stack_max]TypeItem,
    count: *u32,
    depth: u32,
    text: []const u8,
    open: usize,
) bool {
    assert(depth <= alias_depth_max);
    assert(open < text.len);
    assert(text[text.len - 1] == ']');

    const raw_wrapper = scan.trim_ascii(text[0..open]);
    const inner = scan.trim_ascii(text[open + 1 .. text.len - 1]);
    if (inner.len == 0) return false;

    const kind = python_generic_wrapper_kind(context, raw_wrapper) orelse return false;

    switch (kind) {
        .optional => {
            if (count.* == python_type_stack_max) return false;

            stack[count.*] = .{ .depth = depth, .text = inner };
            count.* += 1;

            return true;
        },
        .@"union" => return push_split_members(stack, count, depth, inner, ','),
        .annotated => {
            const first = split_first_argument(inner);
            if (first.len == 0) return false;
            if (count.* == python_type_stack_max) return false;

            stack[count.*] = .{ .depth = depth, .text = first };
            count.* += 1;

            return true;
        },
    }
}

fn python_generic_wrapper_kind(
    context: *const Context,
    raw_wrapper: []const u8,
) ?PythonGenericWrapper {
    assert(context.front.language == .python);
    assert(raw_wrapper.len <= context.source.len);

    var buffer: [import_path_max]u8 = undefined;

    switch (python_module_import_resolve(context, raw_wrapper, &buffer)) {
        .imported => |qualified| {
            if (scan.word_in(&python_typing_optional_paths, qualified)) return .optional;
            if (scan.word_in(&python_typing_union_paths, qualified)) return .@"union";
            if (scan.word_in(&python_typing_annotated_paths, qualified)) return .annotated;
            return null;
        },
        .non_import => return null,
        .unbound => {},
    }

    const wrapper = unqualified(raw_wrapper);
    if (std.mem.eql(u8, wrapper, "Optional")) return .optional;
    if (std.mem.eql(u8, wrapper, "Union")) return .@"union";
    if (std.mem.eql(u8, wrapper, "Annotated")) return .annotated;
    return null;
}

fn python_text_is_numeric_type(context: *const Context, text: []const u8) bool {
    assert(context.front.language == .python);
    assert(text.len <= context.source.len);

    var buffer: [import_path_max]u8 = undefined;

    return switch (python_module_import_resolve(context, text, &buffer)) {
        .imported => |qualified| python_qualified_is_numeric_type(qualified),
        .non_import => false,
        .unbound => names_a_number(context, text),
    };
}

fn python_qualified_is_numeric_type(qualified: []const u8) bool {
    assert(qualified.len > 0);
    assert(qualified.len <= import_path_max);

    if (std.mem.eql(u8, qualified, "decimal.Decimal")) return true;
    if (std.mem.eql(u8, qualified, "fractions.Fraction")) return true;

    if (std.mem.startsWith(u8, qualified, "numbers.")) {
        return scan.word_in(&python_numbers_types, qualified["numbers.".len..]);
    }

    if (std.mem.startsWith(u8, qualified, "builtins.")) {
        return scan.word_in(&python_builtin_numeric_types, qualified["builtins.".len..]);
    }

    return false;
}

fn python_qualified_is_transparent(qualified: []const u8) bool {
    assert(qualified.len > 0);
    assert(qualified.len <= import_path_max);

    if (python_qualified_is_numeric_type(qualified)) return true;

    if (std.mem.startsWith(u8, qualified, "math.")) {
        return qualified.len > "math.".len;
    }

    if (std.mem.startsWith(u8, qualified, "cmath.")) {
        return qualified.len > "cmath.".len;
    }

    if (std.mem.startsWith(u8, qualified, "builtins.")) {
        return scan.word_in(&python_math_builtins, qualified["builtins.".len..]);
    }

    return false;
}

fn python_module_import_resolve(
    context: *const Context,
    text: []const u8,
    buffer: *[import_path_max]u8,
) ModuleImportResolution {
    assert(context.front.language == .python);
    assert(text.len <= context.source.len);

    const dot = std.mem.findScalar(u8, text, '.');
    const head = if (dot) |at| scan.trim_ascii(text[0..at]) else text;
    if (head.len == 0) return .unbound;

    var tail_buffer: [import_path_max]u8 = undefined;
    var tail_length: usize = 0;

    if (dot) |at| {
        const rest = scan.trim_ascii(text[at + 1 ..]);
        if (rest.len == 0) return .unbound;
        if (rest.len + 1 > tail_buffer.len) return .unbound;

        tail_buffer[0] = '.';
        @memcpy(tail_buffer[1..][0..rest.len], rest);
        tail_length = 1 + rest.len;
    }

    const bindings = context.front.bindings();
    if (bindings.scope_count() == 0) return .unbound;

    const binding_index = bindings.binding_newest(module_scope, &.{
        .name = head,
        .source = context.source,
    }) orelse return .unbound;

    const binding = bindings.at(binding_index);
    if (binding.class != .import) return .non_import;

    const qualified = python_import_qualified_name(
        context,
        binding.node,
        tail_buffer[0..tail_length],
        buffer,
    ) orelse return .non_import;

    return .{ .imported = qualified };
}

fn strip_return_marker(spelled: []const u8) []const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(spelled);

    for (return_markers) |marker| {
        if (std.mem.startsWith(u8, text, marker)) text = trim_start(text[marker.len..]);
    }

    assert(text.len <= spelled.len);

    return text;
}

fn unquote_and_unwrap(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);

    for (0..group_depth_max) |_| {
        const before = text.len;

        if (text.len >= 2) {
            const first = text[0];
            const last = text[text.len - 1];

            if (first == last) {
                switch (first) {
                    '"', '\'' => text = scan.trim_ascii(text[1 .. text.len - 1]),
                    else => {},
                }
            }
        }

        text = unwrap_parens_text(text);

        if (text.len == before) break;
    }

    assert(text.len <= raw.len);

    return text;
}

fn unwrap_parens_text(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);

    for (0..group_depth_max) |_| {
        if (text.len < 2) break;
        if (text[0] != '(') break;
        if (text[text.len - 1] != ')') break;
        if (!parens_wrap_whole(text)) break;

        text = scan.trim_ascii(text[1 .. text.len - 1]);
    }

    assert(text.len <= raw.len);

    return text;
}

fn parens_wrap_whole(text: []const u8) bool {
    assert(text.len >= 2);
    assert(text[0] == '(');

    var depth: u32 = 0;
    var quote: u8 = 0;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return false;

                depth -= 1;

                if (depth == 0) return index + 1 == text.len;
            },
            else => {},
        }
    }

    return false;
}

fn has_top_level_char(text: []const u8, needle: u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    assert(needle != 0);

    var depth: u32 = 0;
    var quote: u8 = 0;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => {
                quote = byte;

                continue;
            },
            '(', '[', '{', '<' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '>' => {
                if (index == 0) {
                    depth -|= 1;
                } else if (text[index - 1] == '=') {} else {
                    depth -|= 1;
                }
            },
            else => {},
        }

        if (depth == 0) {
            if (byte == needle) return true;
        }
    }

    return false;
}

fn push_split_members(
    stack: *[python_type_stack_max]TypeItem,
    count: *u32,
    depth: u32,
    text: []const u8,
    separator: u8,
) bool {
    assert(depth <= alias_depth_max);
    assert(text.len <= std.math.maxInt(u32));
    assert(count.* <= python_type_stack_max);

    var level: u32 = 0;
    var quote: u8 = 0;
    var start: usize = 0;
    var pushed: u32 = 0;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => {
                quote = byte;

                continue;
            },
            '(', '[', '{', '<' => level += 1,
            ')', ']', '}' => level -|= 1,
            '>' => {
                if (index == 0) {
                    level -|= 1;
                } else if (text[index - 1] == '=') {} else {
                    level -|= 1;
                }
            },
            else => {},
        }

        if (level > 0) continue;
        if (byte != separator) continue;

        const part = scan.trim_ascii(text[start..index]);
        if (part.len == 0) return false;
        if (count.* == python_type_stack_max) return false;

        stack[count.*] = .{ .depth = depth, .text = part };
        count.* += 1;
        pushed += 1;
        start = index + 1;
    }

    const tail = scan.trim_ascii(text[start..]);

    if (tail.len > 0) {
        if (count.* == python_type_stack_max) return false;

        stack[count.*] = .{ .depth = depth, .text = tail };
        count.* += 1;
        pushed += 1;
    } else if (separator == '|') {
        return false;
    } else {}

    return pushed > 0;
}

fn split_first_argument(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var quote: u8 = 0;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => {
                quote = byte;

                continue;
            },
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 0) return scan.trim_ascii(text[0..index]),
            else => {},
        }
    }

    const result = scan.trim_ascii(text);

    assert(result.len <= text.len);

    return result;
}

fn bracket_open_of(text: []const u8) ?usize {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return null;
    if (text[text.len - 1] != ']') return null;

    var depth: u32 = 0;
    var quote: u8 = 0;
    var cursor = text.len;

    for (0..text.len) |_| {
        cursor -= 1;

        const byte = text[cursor];

        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            ']', ')', '}' => depth += 1,
            '[', '(', '{' => {
                if (depth == 0) return null;

                depth -= 1;

                if (depth == 0) {
                    if (byte != '[') return null;
                    if (cursor == 0) return null;

                    assert(cursor < text.len);

                    return cursor;
                }
            },
            else => {},
        }
    }

    assert(cursor == 0);

    return null;
}

fn names_a_number(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return switch (context.front.language) {
        .python => scan.word_in(&python_numeric_types, unqualified(text)),
        .rust => scan.word_in(&rust_numeric_types, unqualified(text)),
        .javascript, .typescript => scan.word_in(&script_numeric_types, text),
        .zig => scan.word_in(&zig_numeric_types, text) or spells_an_arbitrary_width(text),
        .css, .go, .markup, .odin => false,
    };
}

fn unqualified(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const start = if (std.mem.findLastAny(u8, text, ".:")) |found| found + 1 else 0;
    const result = text[start..];

    assert(result.len <= text.len);

    return result;
}

fn spells_an_arbitrary_width(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return false;

    switch (text[0]) {
        'i', 'u' => {},
        else => return false,
    }

    const digits = text[1..];

    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    if (digits[0] == '0') return digits.len == 1;
    return true;
}

fn aliased_type(context: *const Context, name: []const u8) ?[]const u8 {
    assert(name.len <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (name.len == 0) return null;
    if (context.front.language == .typescript) {
        return assert_return_value_javascript.aliased_type(context, name);
    }

    if (assert_return_value_languages.aliased_type_extra(context, name)) |extra| return extra;

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = root_node },
    });

    for (0..context.front.node_count()) |_| {
        const held = declarations.next() orelse break;

        assert(held.parent().?.category() == .file);

        if (held == .python) {
            if (held.python.kind() == .type_alias) {
                if (python_type_alias_value(context, held.python, name)) |value| return value;

                continue;
            }
        }

        const declaration = held.as_declaration() orelse continue;
        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const value = declaration.value() orelse return null;
        const text = scan.trim_ascii(context.span_text(value.span()));
        if (text.len == 0) return null;
        if (std.mem.eql(u8, text, name)) return null;
        return text;
    }

    return null;
}

fn python_type_alias_value(
    context: *const Context,
    node: PythonView,
    name: []const u8,
) ?[]const u8 {
    assert(node.kind() == .type_alias);
    assert(name.len > 0);

    const alias_name = node.child_first_of(.name_node) orelse return null;
    if (!std.mem.eql(u8, context.span_text(alias_name.span()), name)) return null;

    const value = node.children().last() orelse return null;
    if (value.index() <= alias_name.index()) return null;

    const text = scan.trim_ascii(context.span_text(value.span()));
    if (text.len == 0) return null;
    if (std.mem.eql(u8, text, name)) return null;
    return text;
}

fn peeled_type(context: *const Context, spelled: []const u8) []const u8 {
    assert(spelled.len <= context.source.len);

    var text = scan.trim_ascii(spelled);

    for (return_markers) |marker| {
        if (std.mem.startsWith(u8, text, marker)) text = trim_start(text[marker.len..]);
    }

    assert(text.len <= spelled.len);

    for (0..wrapper_peel_max) |_| {
        const inner = peeled(context, stripped_type(text));

        assert(inner.len <= text.len);

        if (std.mem.eql(u8, inner, text)) break;

        text = inner;
    }

    return text;
}

fn peeled(context: *const Context, spelled: []const u8) []const u8 {
    assert(spelled.len <= context.source.len);

    var text = spelled;

    for (wrapper_markers) |marker| {
        if (std.mem.startsWith(u8, text, marker)) text = trim_start(text[marker.len..]);
    }

    if (std.mem.startsWith(u8, text, "(")) text = text[1..];

    for (context.conventions.optional_markers) |marker| {
        assert(marker.len > 0);

        if (!std.mem.startsWith(u8, text, marker)) continue;

        switch (marker[marker.len - 1]) {
            '<', '(', '[' => {
                text = text[marker.len..];

                break;
            },
            else => {},
        }
    }

    const end = std.mem.findAny(u8, text, ",>)]|") orelse text.len;
    const result = scan.trim_ascii(text[0..end]);

    assert(result.len <= spelled.len);

    return result;
}

fn is_computed(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);

    if (context.front.language == .zig) return zig_is_computed(context, value);

    if (context.front.language == .odin) {
        if (assert_return_value_languages.odin_expression_mix_kind(context, value) == .mix) {
            return false;
        }

        if (assert_return_value_languages.odin_shifts_a_product(context, value)) return false;
    }

    var brackets: IndexBrackets = .{};
    var parens: CallParens = .{};
    var captures: CaptureBars = .{};
    var groups: assert_return_value_groups.OpaqueGroups = .{};
    var strings: assert_return_value_strings.Operators = .{};

    if (negates_a_constant(context, value)) return false;
    if (assert_return_value_strings.spells_a_string(context, value)) return false;

    for (value, 0..) |token, index| {
        brackets.step(context, value, index);
        parens.step(context, value, index);

        if (context.front.language == .python) strings.step(token);
        if (strings.f_string_depth > 0) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind == .string) continue;
        if (groups.step(context, value, index)) continue;
        if (brackets.inside > 0) continue;
        if (parens.inside > 0) continue;
        if (captures.step(context, value, index)) continue;

        const text = context.text(token);

        if (token.kind == .punctuation) {
            if (!strings.builds_a_string(context, value, index)) {
                if (operates_on_the_return(context, value, index)) return true;
            }
        }

        if (computes_by_word_at(context, value, index, text)) {
            if (casts_to_a_pointer(context, value, index)) continue;
            if (!reaches_the_return(context, value, index)) continue;
            if (!cast_applies_to_a_name(context, value, index)) continue;
            return true;
        }
    }

    return false;
}

fn zig_is_computed(context: *const Context, value: []const Token) bool {
    assert(context.front.language == .zig);
    assert(value.len <= context.tokens.len);

    if (negates_a_constant(context, value)) return false;

    var named = false;
    var flags: ZigOperatorFlags = .{};
    var skip_end: u32 = 0;
    var brackets: IndexBrackets = .{};
    var parens: CallParens = .{};
    var captures: CaptureBars = .{};
    var groups: assert_return_value_groups.OpaqueGroups = .{};

    for (value, 0..) |token, index| {
        brackets.step(context, value, index);
        parens.step(context, value, index);

        if (index < skip_end) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind == .string) continue;
        if (groups.step(context, value, index)) continue;
        if (brackets.inside > 0) continue;
        if (parens.inside > 0) continue;
        if (captures.step(context, value, index)) continue;

        const text = context.text(token);

        if (std.mem.eql(u8, text, "@as")) {
            if (leading_type_comma(value, index)) |comma| {
                skip_end = @intCast(comma + 1);

                continue;
            }
        }

        if (is_zig_rotation_call(context, value, index)) {
            if (reaches_the_return(context, value, index)) {
                flags.mix = true;
                named = true;
            }
        }

        if (token.kind == .punctuation) {
            if (flags.record_punctuation(context, value, index)) named = true;
            if (flags.checked) return true;
        }

        if (computes_by_word_at(context, value, index, text)) {
            if (casts_to_a_pointer(context, value, index)) continue;
            if (!reaches_the_return(context, value, index)) continue;
            if (!cast_applies_to_a_name(context, value, index)) continue;

            named = true;

            if (exempt_zig_cast_end(context, value, index, text)) |end| {
                skip_end = end;

                continue;
            }

            return true;
        }
    }

    assert(!flags.checked);

    if (!named) return false;
    return flags.shift and !flags.mix;
}

fn exempt_zig_cast_end(
    context: *const Context,
    value: []const Token,
    index: usize,
    text: []const u8,
) ?u32 {
    assert(context.front.language == .zig);
    assert(index < value.len);
    assert(text.len > 0);
    assert(value.len <= std.math.maxInt(u32));

    if (index + 1 >= value.len) return null;
    if (!value[index + 1].is_punctuation(.paren_open)) return null;

    const close = matching_paren_close(value, index + 1) orelse return null;

    assert(close > index);
    assert(close < value.len);

    if (scan.word_in(&zig_backing_casts, text)) {
        if (!is_closed_backing_int(context, value, index)) return null;
        return @intCast(close + 1);
    }

    if (std.mem.eql(u8, text, "@truncate")) {
        if (!is_exempt_zig_truncate(context, value, .{ .close = close, .index = index })) {
            return null;
        }

        return @intCast(close + 1);
    }

    return null;
}

fn is_exempt_zig_truncate(
    context: *const Context,
    value: []const Token,
    options: struct { close: usize, index: usize },
) bool {
    assert(context.front.language == .zig);
    assert(options.index + 1 < options.close);
    assert(options.close < value.len);

    const argument = unwrap_token_parens(value[options.index + 2 .. options.close]);
    if (argument.len == 0) return false;
    if (is_zig_hash_call(context, argument)) return true;
    if (zig_simple_mix_kind(context, argument, false) == .mix) return true;

    const name_token = zig_truncated_hash_name(context, argument) orelse return false;

    return zig_local_hash_binding(context, name_token);
}

fn zig_truncated_hash_name(context: *const Context, argument: []const Token) ?Token {
    assert(context.front.language == .zig);
    assert(argument.len <= context.tokens.len);

    if (argument.len == 1) {
        if (argument[0].kind == .identifier) return argument[0];
        return null;
    }

    if (argument.len != 3) return null;
    if (argument[0].kind != .identifier) return null;
    if (!scan.word_in(&zig_shift_operators, context.text(argument[1]))) return null;
    if (argument[2].kind != .number) return null;
    return argument[0];
}

fn zig_local_hash_binding(context: *const Context, name_token: Token) bool {
    assert(context.front.language == .zig);
    assert(name_token.kind == .identifier);

    const fn_view = context.function_at(name_token.offset) orelse return false;
    const function = fn_view.as_function() orelse return false;
    const block = block_of(function) orelse return false;
    const name = context.text(name_token);
    var state: ZigHashState = .{};

    assert(name.len > 0);

    zig_local_hash_writes(
        context,
        .{ .block = block, .owner = fn_view, .returned = name_token },
        name,
        &state,
    );

    zig_local_hash_steps(
        context,
        .{ .block = block, .owner = fn_view, .returned = name_token },
        name,
        &state,
    );

    if (state.checked_offset) |checked| {
        if (state.checked_cleared) |cleared| {
            if (checked > cleared) return false;
        } else {
            return false;
        }
    }

    const mixed = state.mix_offset orelse return false;
    if (state.mix_cleared) |cleared| return mixed > cleared;
    return true;
}

fn zig_local_hash_writes(
    context: *const Context,
    options: struct { block: View, owner: View, returned: Token },
    name: []const u8,
    state: *ZigHashState,
) void {
    assert(options.block.category() == .block);
    assert(name.len > 0);

    const outer = options.block.span();
    const target = options.returned.span();
    const extent = Extent.of(outer).clipped(.{ .before = target.offset });
    var writes = context.uses().writes(context, name, extent);

    for (0..writes.remaining()) |_| {
        const node = context.view(writes.next() orelse break);
        if (node.index() <= options.block.index()) continue;
        if (!covers(.{ .inner = node.span(), .outer = outer })) continue;

        const node_owner = context.function_at(node.span().offset);
        if (!same_function(&.{ .left = options.owner, .right = node_owner })) continue;

        const write = zig_write_rhs(context, node, name) orelse continue;

        if (!write_reaches_site(
            context,
            .{ .block = options.block, .node = node, .target = target },
            &.{ .declares = write.declares, .name = name },
        )) continue;

        const unconditional = executes_before_site(
            &.{ .block = options.block, .node = node },
            target,
        );

        if (is_zig_hash_call(context, write.tokens)) {
            state.mix_offset = @max(state.mix_offset orelse 0, write.offset);

            if (unconditional) {
                state.checked_cleared = @max(state.checked_cleared orelse 0, write.offset);
            }

            continue;
        }

        switch (zig_simple_mix_kind(context, write.tokens, false)) {
            .checked => {
                state.checked_offset = @max(state.checked_offset orelse 0, write.offset);
            },
            .mix => {
                state.mix_offset = @max(state.mix_offset orelse 0, write.offset);
            },
            .none => if (unconditional) {
                state.checked_cleared = @max(state.checked_cleared orelse 0, write.offset);
                state.mix_cleared = @max(state.mix_cleared orelse 0, write.offset);
            },
        }
    }
}

fn zig_local_hash_steps(
    context: *const Context,
    options: struct { block: View, owner: View, returned: Token },
    name: []const u8,
    state: *ZigHashState,
) void {
    assert(options.block.category() == .block);
    assert(name.len > 0);

    const outer = options.block.span();
    const tokens = context.tokens_in(outer);
    const first = context.lexer_index_from(outer.offset);
    const target = options.returned.span();
    const extent = Extent.of(outer).clipped(.{ .before = target.offset });
    var steps = context.uses().steps(context, name, extent);

    for (0..steps.remaining()) |_| {
        const position = steps.next() orelse break;
        const index = position - first;
        const token = tokens[index];
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const token_owner = context.function_at(token.offset);
        if (!same_function(&.{ .left = options.owner, .right = token_owner })) continue;

        if (index > 0) {
            if (tokens[index - 1].is_punctuation(.dot)) continue;
        }

        if (index + 1 >= tokens.len) continue;
        if (!assigns_by_operator(context, tokens[index + 1])) continue;

        if (shadowed_at_offset(
            context,
            .{ .block = options.block, .target = target },
            token.offset,
            name,
        )) continue;

        if (scan.word_in(&zig_mix_compound_operators, context.text(tokens[index + 1]))) {
            const rhs_end = compound_rhs_end(tokens, index + 2, false);
            const rhs = without_comments(tokens[index + 2 .. rhs_end]);
            const checked_rhs = if (rhs.len > 0)
                zig_simple_mix_kind(context, rhs, true) == .checked
            else
                false;

            if (checked_rhs) {
                state.checked_offset = @max(state.checked_offset orelse 0, token.offset);
            } else {
                state.mix_offset = @max(state.mix_offset orelse 0, token.offset);
            }
        } else {
            state.checked_offset = @max(state.checked_offset orelse 0, token.offset);
        }
    }
}

fn zig_write_rhs(context: *const Context, node: View, name: []const u8) ?ZigWriteRhs {
    assert(context.front.language == .zig);
    assert(node.span().end() <= context.source.len);
    assert(name.len > 0);

    if (node == .zig) {
        if (node.zig.kind() == .assign_destructure) {
            return zig_destructure_rhs(context, node.zig, name);
        }
    }

    if (node.as_declaration()) |declaration| {
        if (!binds(context, declaration, name)) return null;

        const held = declaration.value() orelse return null;

        return .{
            .declares = true,
            .offset = declaration.view.span().offset,
            .tokens = without_comments(context.tokens_in(held.span())),
        };
    }

    if (node.category() != .assignment) return null;

    const tokens = trim_semicolon(without_comments(context.tokens_in(node.span())));
    const equals = find_top_level_assign(tokens) orelse return null;
    const lhs = tokens[0..equals];
    const rhs = tokens[equals + 1 ..];
    if (lhs.len == 0) return null;
    if (rhs.len == 0) return null;

    const slot = lhs_identifier_slot(context, lhs, name) orelse return null;
    const picked = if (slot.multiple) comma_element(rhs, slot.index) else rhs;

    return .{
        .declares = false,
        .offset = node.span().offset,
        .tokens = without_comments(picked),
    };
}

fn zig_destructure_rhs(context: *const Context, node: ZigView, name: []const u8) ?ZigWriteRhs {
    assert(node.kind() == .assign_destructure);
    assert(name.len > 0);

    const rhs = node.children().last() orelse return null;
    var children = node.children();
    var slot: ?u32 = null;
    var declares = false;
    var ordinal: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.index() >= rhs.index()) break;

        if (zig_destructure_slot_match(context, child, name)) |matched_declares| {
            slot = ordinal;
            declares = matched_declares;

            break;
        }

        ordinal += 1;
    }

    const index = slot orelse return null;
    const target_span = zig_destructure_value_span(rhs, index);

    return .{
        .declares = declares,
        .offset = node.span().offset,
        .tokens = without_comments(context.tokens_in(target_span)),
    };
}

fn zig_simple_mix_kind(
    context: *const Context,
    value: []const Token,
    allow_shifts: bool,
) ZigMixKind {
    assert(context.front.language == .zig);
    assert(value.len <= context.tokens.len);

    if (negates_a_constant(context, value)) return .none;

    var named = false;
    var flags: ZigOperatorFlags = .{};
    var skip_end: u32 = 0;
    var brackets: IndexBrackets = .{};
    var parens: CallParens = .{};
    var captures: CaptureBars = .{};
    var groups: assert_return_value_groups.OpaqueGroups = .{};

    for (value, 0..) |token, index| {
        brackets.step(context, value, index);
        parens.step(context, value, index);

        if (index < skip_end) continue;
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind == .string) continue;
        if (groups.step(context, value, index)) continue;
        if (brackets.inside > 0) continue;
        if (parens.inside > 0) continue;
        if (captures.step(context, value, index)) continue;

        const text = context.text(token);

        if (zig_cast_type_end(context, value, index)) |end| {
            skip_end = end;

            continue;
        }

        if (zig_rotates_into_the_return(context, value, index)) {
            flags.mix = true;
            named = true;
        }

        if (token.kind == .punctuation) {
            if (flags.record_punctuation(context, value, index)) named = true;
            if (flags.checked) return .checked;
        }

        if (computes_by_word_at(context, value, index, text)) {
            if (casts_to_a_pointer(context, value, index)) continue;
            if (!reaches_the_return(context, value, index)) continue;
            if (!cast_applies_to_a_name(context, value, index)) continue;

            named = true;

            if (zig_simple_exempt_cast_end(context, value, index, text)) |end| {
                skip_end = end;

                continue;
            }

            return .checked;
        }
    }

    assert(!flags.checked);

    return flags.classify(.{ .allow_shifts = allow_shifts, .named = named });
}

fn zig_simple_exempt_cast_end(
    context: *const Context,
    value: []const Token,
    index: usize,
    text: []const u8,
) ?u32 {
    assert(context.front.language == .zig);
    assert(index < value.len);
    assert(text.len > 0);
    assert(value.len <= std.math.maxInt(u32));

    if (index + 1 >= value.len) return null;
    if (!value[index + 1].is_punctuation(.paren_open)) return null;

    const close = matching_paren_close(value, index + 1) orelse return null;

    assert(close > index);
    assert(close < value.len);

    if (scan.word_in(&zig_backing_casts, text)) {
        if (!is_closed_backing_int(context, value, index)) return null;
        return @intCast(close + 1);
    }

    if (std.mem.eql(u8, text, "@truncate")) {
        const argument = unwrap_token_parens(value[index + 2 .. close]);
        if (!is_zig_hash_call(context, argument)) return null;
        return @intCast(close + 1);
    }

    return null;
}

fn zig_cast_type_end(context: *const Context, value: []const Token, index: usize) ?u32 {
    assert(context.front.language == .zig);
    assert(index < value.len);

    if (!std.mem.eql(u8, context.text(value[index]), "@as")) return null;

    const comma = leading_type_comma(value, index) orelse return null;
    const end: u32 = @intCast(comma + 1);

    assert(end <= value.len);

    return end;
}

fn zig_rotates_into_the_return(
    context: *const Context,
    value: []const Token,
    index: usize,
) bool {
    assert(context.front.language == .zig);
    assert(index < value.len);

    if (!is_zig_rotation_call(context, value, index)) return false;
    return reaches_the_return(context, value, index);
}

fn is_zig_rotation_call(context: *const Context, value: []const Token, index: usize) bool {
    assert(context.front.language == .zig);
    assert(index < value.len);

    if (value[index].kind != .identifier) return false;
    if (!scan.word_in(&zig_rotation_callees, context.text(value[index]))) return false;

    const next = next_significant(value, index + 1) orelse return false;

    return value[next].is_punctuation(.paren_open);
}

fn is_zig_hash_call(context: *const Context, raw: []const Token) bool {
    assert(context.front.language == .zig);
    assert(raw.len <= context.tokens.len);

    const tokens = unwrap_token_parens(raw);
    if (tokens.len < 3) return false;
    if (!tokens[tokens.len - 1].is_punctuation(.paren_close)) return false;

    const open = group_opener(tokens, tokens.len - 1) orelse return false;
    if (open == 0) return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const callee = tokens[open - 1];
    if (callee.kind != .identifier) return false;
    if (!zig_call_prefix_is_path(context, tokens[0..open])) return false;

    const name = context.text(callee);

    if (std.mem.eql(u8, name, "final")) {
        if (open < 2) return false;
        if (!tokens[open - 2].is_punctuation(.dot)) return false;
        return without_comments(tokens[open + 1 .. tokens.len - 1]).len == 0;
    }

    if (scan.word_in(&zig_hash_callees, name)) return true;
    if (std.mem.endsWith(u8, name, "_hash")) return true;
    return zig_path_contains_hash_module(context, tokens[0 .. open - 1]);
}

fn zig_call_prefix_is_path(context: *const Context, prefix: []const Token) bool {
    assert(prefix.len > 0);
    assert(prefix.len <= context.tokens.len);

    var depth: u32 = 0;

    for (prefix, 0..) |token, index| {
        if (!Token.is_significant(token.kind)) continue;

        if (token.opens_a_group()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            if (depth == 0) return false;

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .identifier) continue;
        if (token.is_punctuation(.dot)) continue;

        if (token.kind == .punctuation) {
            if (assert_return_value_checks.ends_an_operand(context, prefix, index)) continue;
        }

        return false;
    }

    return depth == 0;
}

fn zig_path_contains_hash_module(context: *const Context, prefix: []const Token) bool {
    assert(context.front.language == .zig);
    assert(prefix.len <= context.tokens.len);

    var depth: u32 = 0;

    for (prefix) |token| {
        if (token.opens_a_group()) depth += 1;
        if (token.closes_a_group()) depth -|= 1;
        if (depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), "hash")) return true;
    }

    return false;
}

fn is_closed_backing_int(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (context.front.language != .zig) return false;
    if (!scan.word_in(&zig_backing_casts, context.text(value[index]))) return false;
    if (index + 1 >= value.len) return false;
    if (!value[index + 1].is_punctuation(.paren_open)) return false;

    const close = matching_paren_close(value, index + 1) orelse return false;
    const argument = unwrap_token_parens(value[index + 2 .. close]);
    if (argument.len == 0) return false;

    const fn_view = context.function_at(value[index].offset) orelse return false;
    const function = fn_view.as_function() orelse return false;
    const typed = assert_return_value_types.zig_expression_type(
        context,
        function,
        argument,
    ) orelse return false;

    return assert_return_value_types.is_closed_backing_type(context, function, typed);
}

fn opens_a_forwarded_call(context: *const Context, value: []const Token, open: usize) bool {
    assert(open < value.len);
    assert(value[open].is_punctuation(.paren_open));

    const previous = significant_previous(value, open) orelse return false;
    const before = value[previous];

    if (before.is_punctuation(.paren_close)) {
        if (parenthesized_number_call(context, value, previous)) return false;
        return true;
    }
    if (before.is_punctuation(.bracket_close)) return true;
    if (before.kind == .identifier) return !is_transparent_callee(context, value, previous);

    if (before.is_punctuation(.greater)) {
        const callee = generic_callee_index(context, value, previous) orelse return false;

        return !is_transparent_callee(context, value, callee);
    }

    return false;
}

fn is_transparent_callee(context: *const Context, value: []const Token, callee: usize) bool {
    assert(callee < value.len);
    assert(value.len <= context.tokens.len);

    if (context.front.language == .python) {
        return python_is_transparent_callee(context, value, callee);
    }

    const text = context.text(value[callee]);
    const previous = significant_previous(value, callee);
    const dotted = if (previous) |at| value[at].is_punctuation(.dot) else false;

    if (!dotted) {
        if (casts(context, text)) return true;

        if (context.front.language == .zig) {
            if (scan.word_in(&arithmetic_builtins, text)) return true;
            if (scan.word_in(&zig_math_builtins, text)) return true;
        }
    }

    if (context.front.language == .zig) {
        if (std.mem.eql(u8, text, "lossyCast")) return true;
    }

    if (context.front.language == .rust) {
        if (scan.word_in(&rust_transparent_wrappers, text)) return true;
    }

    if (names_a_number_call(context, value[callee])) return true;

    if (dotted) {
        const receiver = significant_previous(value, previous.?) orelse return false;
        if (scan.word_in(&math_modules, context.text(value[receiver]))) return true;
    }

    return false;
}

fn python_is_transparent_callee(context: *const Context, value: []const Token, callee: usize) bool {
    assert(context.front.language == .python);
    assert(callee < value.len);

    const previous = significant_previous(value, callee);
    const dotted = if (previous) |at| value[at].is_punctuation(.dot) else false;

    if (!dotted) {
        if (python_binding_of_token(context, value[callee]) == null) {
            const text = context.text(value[callee]);
            if (casts(context, text)) return true;
            if (scan.word_in(&python_math_builtins, text)) return true;
            return names_a_number_call(context, value[callee]);
        }

        var buffer: [import_path_max]u8 = undefined;
        const qualified = python_resolve_symbol_path(context, value[callee], "", &buffer) orelse
            return false;

        return python_qualified_is_transparent(qualified);
    }

    const dot = previous.?;
    const receiver = significant_previous(value, dot) orelse return false;
    if (value[receiver].kind != .identifier) return false;

    const head = python_chain_head_index(value, callee);
    var tail_buffer: [import_path_max]u8 = undefined;
    const dotted_path = python_dotted_path_tokens(
        context,
        value[head .. callee + 1],
        &tail_buffer,
    ) orelse return false;

    if (python_binding_of_token(context, dotted_path.head) == null) {
        if (scan.word_in(&python_math_modules, context.text(value[receiver]))) return true;
        return names_a_number_call(context, value[callee]);
    }

    var resolved_buffer: [import_path_max]u8 = undefined;
    const qualified = python_resolve_symbol_path(
        context,
        dotted_path.head,
        dotted_path.tail,
        &resolved_buffer,
    ) orelse return false;

    return python_qualified_is_transparent(qualified);
}

fn python_chain_head_index(value: []const Token, callee: usize) u32 {
    assert(callee < value.len);
    assert(value.len <= std.math.maxInt(u32));

    var head = callee;

    for (0..path_segment_count_max) |_| {
        const dot = significant_previous(value, head) orelse break;
        if (!value[dot].is_punctuation(.dot)) break;

        const before = significant_previous(value, dot) orelse break;
        if (value[before].kind != .identifier) break;

        head = before;
    }

    assert(head <= callee);

    return @intCast(head);
}

fn python_binding_of_token(context: *const Context, token: Token) ?Binding {
    assert(context.front.language == .python);
    assert(token.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn python_bound_value(context: *const Context, node_index: u32) ?View {
    assert(context.front.language == .python);
    assert(node_index <= context.front.node_count());

    if (node_index >= context.front.node_count()) return null;

    const declaration = context.view(node_index).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn prepend_tail(buffer: *[import_path_max]u8, start: *usize, part: []const u8) bool {
    assert(start.* <= buffer.len);
    assert(part.len <= buffer.len);

    if (part.len == 0) return true;
    if (part.len > start.*) return false;

    start.* -= part.len;
    @memcpy(buffer[start.*..][0..part.len], part);

    return true;
}

fn python_dotted_path_tokens(
    context: *const Context,
    tokens: []const Token,
    buffer: *[import_path_max]u8,
) ?DottedPath {
    assert(context.front.language == .python);
    assert(tokens.len <= context.tokens.len);

    var head: ?Token = null;
    var expect_dot = false;
    var length: usize = 0;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (head == null) {
            if (token.kind != .identifier) return null;

            head = token;
            expect_dot = true;

            continue;
        }

        if (expect_dot) {
            if (!token.is_punctuation(.dot)) return null;

            expect_dot = false;

            continue;
        }

        if (token.kind != .identifier) return null;

        const segment = context.text(token);
        if (length + 1 + segment.len > buffer.len) return null;

        buffer[length] = '.';
        @memcpy(buffer[length + 1 ..][0..segment.len], segment);
        length += 1 + segment.len;
        expect_dot = true;
    }

    const first = head orelse return null;
    if (!expect_dot) return null;

    return .{ .head = first, .tail = buffer[0..length] };
}

fn python_resolve_symbol_path(
    context: *const Context,
    head: Token,
    tail_initial: []const u8,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(head.end() <= context.source.len);
    assert(tail_initial.len <= buffer.len);

    var current = head;
    var tail_buffer: [import_path_max]u8 = undefined;
    var tail_start: usize = import_path_max;

    if (!prepend_tail(&tail_buffer, &tail_start, tail_initial)) return null;

    for (0..alias_depth_max) |_| {
        const bound = python_binding_of_token(context, current) orelse return null;

        switch (bound.class) {
            .import => return python_import_qualified_name(
                context,
                bound.node,
                tail_buffer[tail_start..],
                buffer,
            ),
            .local, .constant => {
                const value = python_bound_value(context, bound.node) orelse return null;
                var part_buffer: [import_path_max]u8 = undefined;
                const dotted = python_dotted_path_tokens(
                    context,
                    context.tokens_in(value.span()),
                    &part_buffer,
                ) orelse return null;

                if (!prepend_tail(&tail_buffer, &tail_start, dotted.tail)) return null;
                if (dotted.head.offset == current.offset) return null;

                current = dotted.head;
            },
            else => return null,
        }
    }

    return null;
}

fn python_import_qualified_name(
    context: *const Context,
    node_index: u32,
    suffix: []const u8,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(suffix.len <= buffer.len);

    if (node_index >= context.front.node_count()) return null;

    const alias_view = switch (context.view(node_index)) {
        .python => |held| held,
        else => return null,
    };

    if (alias_view.kind() != .alias) return null;

    const alias = alias_view.as_alias() orelse return null;
    const import_view = alias_view.parent() orelse return null;
    const import = import_view.as_import() orelse return null;
    if (import.level() > 0) return null;

    var length: u32 = 0;

    if (import_view.kind() == .import_from) {
        if (!python_append_module_segments(context.source, import_view, buffer, &length)) {
            return null;
        }
    }

    const root_only = import_view.kind() == .import and alias.asname_token() == null;

    if (!python_append_alias_segments(
        context.source,
        alias_view,
        alias.asname_token(),
        root_only,
        buffer,
        &length,
    )) return null;

    if (length == 0) return null;
    if (@as(usize, length) + suffix.len > buffer.len) return null;

    @memcpy(buffer[length..][0..suffix.len], suffix);
    length += @intCast(suffix.len);

    return buffer[0..length];
}

fn python_append_module_segments(
    source: []const u8,
    import_view: PythonView,
    buffer: *[import_path_max]u8,
    length: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(length.* <= buffer.len);
    assert(import_view.kind() == .import_from);

    var positions = import_view.positions();
    var started = false;

    for (0..import_view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = import_view.token_kind(position);
        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;

        const text = import_view.token_at(position).text(source);
        if (!append_dotted(buffer, length, text)) return false;
    }

    return true;
}

fn python_append_alias_segments(
    source: []const u8,
    alias_view: PythonView,
    asname: ?u32,
    root_only: bool,
    buffer: *[import_path_max]u8,
    length: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(length.* <= buffer.len);
    assert(alias_view.kind() == .alias);

    var identifiers = alias_view.positions_of(.identifier);

    for (0..alias_view.raw.len + 1) |_| {
        const position = identifiers.next() orelse break;

        if (asname) |held| {
            if (position >= held) break;
        }

        const text = alias_view.token_at(position).text(source);
        if (!append_dotted(buffer, length, text)) return false;
        if (root_only) break;
    }

    return true;
}

fn append_dotted(buffer: *[import_path_max]u8, length: *u32, segment: []const u8) bool {
    assert(length.* <= buffer.len);
    assert(segment.len > 0);

    const need = segment.len + @as(usize, @intFromBool(length.* > 0));
    if (@as(usize, length.*) + need > buffer.len) return false;

    if (length.* > 0) {
        buffer[length.*] = '.';
        length.* += 1;
    }

    @memcpy(buffer[length.*..][0..segment.len], segment);
    length.* += @intCast(segment.len);

    return true;
}

fn names_a_number_call(context: *const Context, callee: Token) bool {
    assert(callee.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const text = context.text(callee);

    return switch (context.front.language) {
        .go, .odin => number_types.converts(context, callee),
        .python => scan.word_in(&python_numeric_types, text),
        .javascript, .typescript => scan.word_in(&script_numeric_constructors, text),
        .css, .markup, .rust, .zig => false,
    };
}

fn converts_by_call(language: scylla.Language) bool {
    return language == .go or language == .odin;
}

fn parenthesized_number_call(context: *const Context, value: []const Token, close: usize) bool {
    assert(close < value.len);
    assert(value[close].is_punctuation(.paren_close));

    if (!converts_by_call(context.front.language)) return false;

    const open = enclosing_paren_open(value, close) orelse return false;
    const inner = unwrap_token_parens(value[open + 1 .. close]);
    if (inner.len != 1) return false;
    if (inner[0].kind != .identifier) return false;
    return names_a_number_call(context, inner[0]);
}

fn conversion_call_open(context: *const Context, value: []const Token, index: usize) ?usize {
    assert(index < value.len);
    assert(value.len <= std.math.maxInt(u32));

    var end_index = index;

    if (converts_by_call(context.front.language)) {
        var start = index;

        for (0..group_depth_max) |_| {
            const open = significant_previous(value, start) orelse break;
            if (!value[open].is_punctuation(.paren_open)) break;

            const close = next_significant(value, end_index + 1) orelse break;
            if (!value[close].is_punctuation(.paren_close)) break;
            if (matching_paren_close(value, open) != close) break;

            start = open;
            end_index = close;
        }
    }

    const call_open = next_significant(value, end_index + 1) orelse return null;
    if (!value[call_open].is_punctuation(.paren_open)) return null;
    return call_open;
}

fn generic_callee_index(context: *const Context, value: []const Token, close: usize) ?usize {
    assert(close < value.len);
    assert(value[close].is_punctuation(.greater));

    if (context.front.language == .rust) return rust_generic_callee(context, value, close);
    if (!std.mem.eql(u8, context.text(value[close]), angle_close)) return null;

    var depth: u32 = 0;
    var cursor = close;

    for (0..close + 1) |_| {
        const token = value[cursor];
        const text = context.text(token);

        if (std.mem.eql(u8, text, angle_close)) {
            depth += 1;
        } else if (std.mem.eql(u8, text, angle_open)) {
            if (depth == 0) return null;

            depth -= 1;

            if (depth == 0) return callee_before_generic(context, value, cursor);
        } else if (separates_operands(context, token)) {
            return null;
        } else {}

        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}

fn rust_generic_callee(context: *const Context, value: []const Token, close: usize) ?usize {
    assert(context.front.language == .rust);
    assert(close < value.len);

    const first = context.lexer_index_at(value[0].offset) orelse return null;
    const last = context.lexer_index_at(value[close].offset) orelse return null;
    const separator = rust_paths.turbofish_start(context, last) orelse return null;
    const callee = context.significant_before(separator) orelse return null;
    if (callee < first) return null;
    if (context.tokens[callee].kind != .identifier) return null;

    assert(callee < last);

    return callee - first;
}

fn callee_before_generic(context: *const Context, value: []const Token, open: usize) ?usize {
    assert(open < value.len);
    assert(value.len <= context.tokens.len);

    if (open == 0) return null;

    var before = open - 1;

    if (std.mem.eql(u8, context.text(value[before]), "::")) {
        if (before == 0) return null;

        before -= 1;
    } else if (value[before].is_punctuation(.colon)) {
        if (before < 2) return null;
        if (!value[before - 1].is_punctuation(.colon)) return null;

        before -= 2;
    } else {}

    if (value[before].kind != .identifier) return null;

    assert(before < open);

    return before;
}

pub fn unwrap_token_parens(tokens: []const Token) []const Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var inner = without_comments(tokens);

    for (0..group_depth_max) |_| {
        if (!spells_a_group(inner)) break;

        inner = without_comments(inner[1 .. inner.len - 1]);
    }

    assert(inner.len <= tokens.len);

    return inner;
}

fn operates_on_the_return(context: *const Context, value: []const Token, index: usize) bool {
    assert(value.len <= context.tokens.len);
    assert(index < value.len);

    if (!operates_at(context, value, index)) return false;
    if (!applies_to_a_name(context, value, index)) return false;
    return reaches_the_return(context, value, index);
}

fn reaches_the_return(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    const applied = conversion_applied(context, value, index) orelse index;

    if (decides_a_condition(context, value, applied)) return false;

    if (applied != index) {
        if (matching_paren_close(value, applied)) |call_close| {
            if (assert_return_value_checks.after_close_is_member_or_call(
                context,
                value,
                call_close,
            )) return false;
        }
    }

    if (assert_return_value_checks.in_receiver_or_callee(context, value, applied)) return false;
    return !belongs_to_a_closure(context, value, index);
}

fn conversion_applied(context: *const Context, value: []const Token, index: usize) ?usize {
    assert(index < value.len);

    if (!converts_by_call(context.front.language)) return null;
    if (value[index].kind != .identifier) return null;
    if (!names_a_number_call(context, value[index])) return null;

    const call_open = conversion_call_open(context, value, index) orelse return null;

    assert(call_open > index);

    return call_open;
}

fn casts_to_a_pointer(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    const text = context.text(value[index]);
    const rest = value[index + 1 ..];

    switch (context.front.language) {
        .css, .go, .javascript, .markup, .odin, .python, .typescript => return false,
        .rust => return opens_a_pointer_type(context, rest),
        .zig => {},
    }

    if (scan.word_in(&pointer_casts, text)) return true;
    if (!scan.word_in(&type_coercions, text)) return false;
    if (rest.len < 2) return false;
    if (!rest[0].is_punctuation(.paren_open)) return false;
    return opens_a_pointer_type(context, rest[1..]);
}

fn opens_a_pointer_type(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);

    if (tokens.len == 0) return false;
    return scan.word_in(&pointer_sigils, context.text(tokens[0]));
}

fn decides_a_condition(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    var cursor = index;

    for (0..group_depth_max) |_| {
        if (compares_at(context, value, cursor)) return true;
        if (sits_in_condition_clause(context, value, cursor)) return true;

        const open = enclosing_paren_open(value, cursor) orelse return false;

        if (significant_previous(value, open)) |previous| {
            const before = value[previous];
            if (before.is_keyword(.branch)) return true;
            if (before.is_keyword(.match)) return true;
        }

        cursor = open;
    }

    return false;
}

fn compares_at(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    const first = operand_start(context, value, index);
    const last = operand_end(context, value, index);
    var angle_count: u32 = 0;
    var depth: u32 = 0;

    assert(first <= index);
    assert(last > index);

    for (value[first..last]) |token| {
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            const text = context.text(token);
            if (scan.word_in(&comparisons, text)) return true;

            if (scan.word_in(&angles, text)) {
                if (!bounds_a_turbofish(context, token)) angle_count += 1;
            }
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return angle_count == 1;
}

fn bounds_a_turbofish(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .rust) return false;

    var open = context.lexer_index_at(token.offset) orelse return false;

    if (token.is_punctuation(.greater)) {
        open = rust_paths.angle_open(context, open) orelse return false;
    }

    const before = context.significant_before(open) orelse return false;

    assert(before < open);

    return context.is_path_separator(context.tokens[before]);
}

fn sits_in_condition_clause(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    switch (context.front.language) {
        .python, .rust => return follows_unparenthesised_condition(value, index),
        .javascript, .odin, .typescript => return precedes_ternary_question(context, value, index),
        .css, .go, .markup, .zig => return false,
    }
}

fn follows_unparenthesised_condition(value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= std.math.maxInt(u32));

    var cursor = index;
    var depth: u32 = 0;

    for (0..index) |_| {
        const token = value[cursor - 1];

        if (token.closes_a_group_or_block()) depth += 1;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) return false;

            depth -= 1;
        }

        if (depth == 0) {
            if (token.is_keyword(.branch)) return true;
            if (token.is_keyword(.match)) return true;
            if (token.is_keyword(.branch_else)) return false;
            if (token.is_punctuation(.comma)) return false;
            if (token.is_punctuation(.semicolon)) return false;
            if (token.is_punctuation(.colon)) return false;
        }

        cursor -= 1;
    }

    return false;
}

fn precedes_ternary_question(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    var depth: u32 = 0;

    for (value[index + 1 ..]) |token| {
        if (token.closes_a_group_or_block()) {
            if (depth == 0) return false;

            depth -= 1;
        }

        if (depth == 0) {
            if (std.mem.eql(u8, context.text(token), "?")) return true;
            if (token.is_punctuation(.colon)) return false;
            if (token.is_punctuation(.comma)) return false;
            if (token.is_punctuation(.semicolon)) return false;
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return false;
}

fn enclosing_paren_open(value: []const Token, index: usize) ?usize {
    assert(index < value.len);
    assert(value.len <= std.math.maxInt(u32));

    var cursor = index;
    var depth: u32 = 0;

    for (0..index) |_| {
        const token = value[cursor - 1];

        if (token.closes_a_group_or_block()) depth += 1;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) {
                if (!token.is_punctuation(.paren_open)) return null;

                const open = cursor - 1;

                assert(open < index);

                return open;
            }

            depth -= 1;
        }

        cursor -= 1;
    }

    return null;
}

fn operand_start(context: *const Context, value: []const Token, index: usize) usize {
    assert(index < value.len);

    var cursor = index;
    var depth: u32 = 0;

    for (0..index) |_| {
        const token = value[cursor - 1];

        if (token.closes_a_group_or_block()) depth += 1;

        if (token.opens_a_group_or_block()) {
            if (depth == 0) return cursor;

            depth -= 1;
        }

        if (depth == 0) {
            if (separates_operands(context, token)) return cursor;
        }

        cursor -= 1;
    }

    assert(cursor == 0);

    return cursor;
}

fn operand_end(context: *const Context, value: []const Token, index: usize) usize {
    assert(index < value.len);

    var depth: u32 = 0;

    for (value[index + 1 ..], index + 1..) |token, position| {
        if (token.closes_a_group_or_block()) {
            if (depth == 0) return position;

            depth -= 1;
        }

        if (depth == 0) {
            if (separates_operands(context, token)) return position;
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return value.len;
}

pub fn separates_operands(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.ampersand_double)) return true;
    if (token.is_punctuation(.bar_double)) return true;
    return scan.word_in(&operand_separators, context.text(token));
}

fn belongs_to_a_closure(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value[index].offset >= value[0].offset);

    const inner = context.function_at(value[index].offset) orelse return false;
    const outer = context.function_at(value[0].offset) orelse return true;

    return inner.index() != outer.index();
}

fn operates_at(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    const text = context.text(value[index]);

    assert(text.len > 0);

    if (is_arithmetic(context, text)) return true;
    if (splits_a_shift(context, value, index)) return true;
    if (!scan.word_in(&bitwise, text)) return false;
    if (is_split_logical_operator(context, value, index, text)) return false;

    if (excludes_a_bitwise(context, text)) return false;

    const previous = significant_previous(value, index) orelse return false;
    if (!assert_return_value_checks.ends_an_operand(context, value, previous)) return false;

    const operand = assert_return_value_checks.left_operand_slice(context, value, previous);

    return assert_return_value_flags.range_of(context, operand) != .flag;
}

fn is_split_logical_operator(
    context: *const Context,
    value: []const Token,
    index: usize,
    text: []const u8,
) bool {
    assert(index < value.len);
    assert(text.len > 0);

    if (!std.mem.eql(u8, text, "&")) {
        if (!std.mem.eql(u8, text, "|")) return false;
    }

    const token = value[index];

    if (index > 0) {
        const previous = value[index - 1];

        if (previous.end() == token.offset) {
            if (std.mem.eql(u8, context.text(previous), text)) return true;
        }
    }

    if (index + 1 < value.len) {
        const next = value[index + 1];

        if (token.end() == next.offset) {
            if (std.mem.eql(u8, context.text(next), text)) return true;
        }
    }

    return false;
}

fn excludes_a_bitwise(context: *const Context, text: []const u8) bool {
    assert(text.len > 0);

    return switch (context.front.language) {
        .rust => std.mem.eql(u8, text, capture_bar),
        .odin => std.mem.eql(u8, text, pointer_caret),
        .css, .go, .javascript, .markup, .python, .typescript, .zig => false,
    };
}

fn opens_a_capture(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (index == 0) return true;

    const before = value[index - 1];

    if (!assert_return_value_checks.ends_an_operand(context, value, index - 1)) return true;
    if (!before.is_punctuation(.paren_close)) return false;

    const opener = group_opener(value, index - 1) orelse return true;
    if (opener == 0) return false;

    const keyword = value[opener - 1];

    if (keyword.is_keyword(.branch)) return true;
    return keyword.is_keyword(.loop);
}

fn group_opener(value: []const Token, close: usize) ?usize {
    assert(close < value.len);
    assert(value[close].closes_a_group());

    var depth: u32 = 0;
    var cursor = close;

    for (0..close + 1) |_| {
        const token = value[cursor];

        if (token.closes_a_group()) depth += 1;
        if (token.opens_a_group()) depth -= 1;
        if (depth == 0) return cursor;
        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}

fn splits_a_shift(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    if (index == 0) return false;
    if (index + 1 >= value.len) return false;

    const token = value[index];
    const next = value[index + 1];
    const text = context.text(token);

    if (next.offset != token.end()) return false;
    if (!assert_return_value_checks.ends_an_operand(context, value, index - 1)) return false;
    if (!std.mem.eql(u8, context.text(next), text)) return false;
    if (std.mem.eql(u8, text, angle_open)) return true;
    if (!std.mem.eql(u8, text, angle_close)) return false;
    return angle_depth(context, value[0..index]) == 0;
}

fn angle_depth(context: *const Context, value: []const Token) u32 {
    var depth: u32 = 0;

    assert(value.len <= std.math.maxInt(u32));

    for (value, 0..) |token, index| {
        const text = context.text(token);

        if (std.mem.eql(u8, text, angle_close)) {
            depth -|= 1;

            continue;
        }

        if (!std.mem.eql(u8, text, angle_open)) continue;
        if (pairs_with_a_twin(context, value, index)) continue;

        depth += 1;
    }

    assert(depth <= value.len);

    return depth;
}

fn pairs_with_a_twin(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    const token = value[index];

    if (index > 0) {
        const before = value[index - 1];

        if (std.mem.eql(u8, context.text(before), angle_open)) {
            if (before.end() == token.offset) return true;
        }
    }

    if (index + 1 >= value.len) return false;

    const after = value[index + 1];
    if (!std.mem.eql(u8, context.text(after), angle_open)) return false;
    return token.end() == after.offset;
}

fn computes_by_word_at(
    context: *const Context,
    value: []const Token,
    index: usize,
    text: []const u8,
) bool {
    assert(index < value.len);
    assert(text.len <= context.source.len);

    if (is_zig_math_cast(context, value, index, text)) return true;

    if (converts_by_call(context.front.language)) {
        if (names_a_number_call(context, value[index])) {
            if (is_single_argument_call_at(context, value, index)) return true;
        }
    }

    if (significant_previous(value, index)) |previous| {
        if (value[previous].is_punctuation(.dot)) return false;
    }

    if (context.front.language == .zig) {
        if (scan.word_in(&zig_non_failing_casts, text)) return false;
        if (casts(context, text)) return true;
        return scan.word_in(&arithmetic_builtins, text);
    }

    return casts(context, text);
}

fn is_single_argument_call_at(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= std.math.maxInt(u32));

    const open = conversion_call_open(context, value, index) orelse return false;
    const close = matching_paren_close(value, open) orelse return false;
    if (open + 1 >= close) return false;
    return comma_first_inside(value, .{ .close = close, .open = open }) == null;
}

fn is_zig_math_cast(
    context: *const Context,
    value: []const Token,
    index: usize,
    text: []const u8,
) bool {
    assert(index < value.len);
    assert(text.len <= context.source.len);

    if (context.front.language != .zig) return false;
    if (index + 1 >= value.len) return false;
    if (!value[index + 1].is_punctuation(.paren_open)) return false;
    return std.mem.eql(u8, text, "lossyCast");
}

fn cast_applies_to_a_name(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    return switch (context.front.language) {
        .zig => zig_cast_applies_to_a_name(context, value, index),
        .rust => rust_cast_applies_to_a_name(context, value, index),
        .typescript => index > 0 and names_before(context, value, index - 1),
        .odin => odin_cast_applies_to_a_name(context, value, index),
        .go => go_conversion_applies_to_a_name(context, value, index),
        .css, .javascript, .markup, .python => true,
    };
}

fn rust_cast_applies_to_a_name(context: *const Context, value: []const Token, index: usize) bool {
    assert(context.front.language == .rust);
    assert(index < value.len);

    const previous = significant_previous(value, index) orelse return false;
    const operand = assert_return_value_checks.left_operand_slice(context, value, previous);
    if (!assert_return_value_checks.slice_names_a_runtime_value(context, operand)) return false;
    return assert_return_value_flags.range_of(context, operand) == .unbounded;
}

fn go_conversion_applies_to_a_name(
    context: *const Context,
    value: []const Token,
    index: usize,
) bool {
    assert(context.front.language == .go);
    assert(index < value.len);

    const open = conversion_call_open(context, value, index) orelse return false;
    const close = matching_paren_close(value, open) orelse return false;
    const inner = value[open + 1 .. close];

    return assert_return_value_checks.slice_names_a_runtime_value(context, inner);
}

fn zig_cast_applies_to_a_name(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (index + 1 >= value.len) return false;
    if (!value[index + 1].is_punctuation(.paren_open)) return false;

    const close = matching_paren_close(value, index + 1) orelse return false;
    const text = context.text(value[index]);
    var start = index + 2;

    if (scan.word_in(&zig_leading_type_calls, text)) {
        const comma = comma_first_inside(
            value,
            .{ .close = close, .open = index + 1 },
        ) orelse return false;

        start = comma + 1;
    }

    if (start >= close) return false;
    return assert_return_value_checks.slice_names_a_runtime_value(context, value[start..close]);
}

fn odin_cast_applies_to_a_name(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (names_a_number_call(context, value[index])) {
        const open = conversion_call_open(context, value, index) orelse return false;
        const close = matching_paren_close(value, open) orelse return false;
        const inner = value[open + 1 .. close];
        if (!assert_return_value_checks.slice_names_a_runtime_value(context, inner)) return false;
        return assert_return_value_flags.range_of(context, inner) == .unbounded;
    }

    var cursor = index + 1;

    if (cursor < value.len) {
        if (value[cursor].is_punctuation(.paren_open)) {
            const close = matching_paren_close(value, cursor) orelse return false;

            cursor = close + 1;
        }
    }

    if (cursor >= value.len) return false;

    const operand = assert_return_value_checks.right_operand_slice(context, value, cursor);
    if (!assert_return_value_checks.slice_names_a_runtime_value(context, operand)) return false;
    return assert_return_value_flags.range_of(context, operand) == .unbounded;
}

fn matching_paren_close(value: []const Token, open: usize) ?usize {
    assert(open < value.len);
    assert(value[open].is_punctuation(.paren_open));

    var depth: u32 = 0;

    for (value[open..], open..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;

        if (token.closes_a_group_or_block()) {
            if (depth == 0) return null;

            depth -= 1;

            if (depth == 0) return position;
        }
    }

    return null;
}

fn comma_first_inside(
    value: []const Token,
    options: struct { close: usize, open: usize },
) ?usize {
    assert(options.open < options.close);
    assert(options.close < value.len);

    var depth: u32 = 0;

    for (value[options.open + 1 .. options.close], options.open + 1..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            if (token.is_punctuation(.comma)) return position;
        }
    }

    return null;
}

fn leading_type_comma(tokens: []const Token, cursor: usize) ?usize {
    assert(cursor < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (cursor + 1 >= tokens.len) return null;
    if (!tokens[cursor + 1].is_punctuation(.paren_open)) return null;

    const close = matching_paren_close(tokens, cursor + 1) orelse return null;

    return comma_first_inside(tokens, .{ .close = close, .open = cursor + 1 });
}

fn applies_to_a_name(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);
    assert(value.len <= context.tokens.len);

    if (dereferences(context, value, index)) return false;

    if (significant_previous(value, index)) |previous| {
        if (names_before(context, value, previous)) return true;
    }

    return names_after(context, value, @intCast(index + 1));
}

fn names_before(context: *const Context, value: []const Token, last: usize) bool {
    assert(last < value.len);
    assert(value.len <= context.tokens.len);

    var end = last;

    for (0..value.len) |_| {
        const operand = assert_return_value_checks.left_operand_slice(context, value, end);
        if (assert_return_value_checks.slice_names_a_runtime_value(context, operand)) return true;
        if (context.front.language != .rust) return false;

        const keyword = significant_previous(value, end + 1 - operand.len) orelse return false;
        if (!std.mem.eql(u8, context.text(value[keyword]), "as")) return false;

        end = significant_previous(value, keyword) orelse return false;
    }

    return false;
}

fn names_after(context: *const Context, value: []const Token, first: u32) bool {
    assert(first <= value.len);
    assert(value.len <= context.tokens.len);

    const operand = assert_return_value_checks.right_operand_slice(context, value, first);

    return assert_return_value_checks.slice_names_a_runtime_value(context, operand);
}

fn dereferences(context: *const Context, value: []const Token, index: usize) bool {
    assert(index < value.len);

    const text = context.text(value[index]);

    assert(text.len > 0);

    if (!scan.word_in(&prefix_stars, text)) return false;

    const previous = significant_previous(value, index) orelse return true;
    if (!assert_return_value_checks.ends_an_operand(context, value, previous)) return true;
    return casts(context, context.text(value[previous]));
}

fn negates_a_constant(context: *const Context, value: []const Token) bool {
    if (value.len < 4) return false;
    if (!std.mem.eql(u8, context.text(value[0]), negation)) return false;

    assert(value[value.len - 1].end() <= context.source.len);

    var open: u32 = 1;

    for (value[1..]) |token| {
        if (token.is_punctuation(.paren_open)) break;

        if (Token.is_significant(token.kind)) {
            if (token.kind != .identifier) {
                if (!token.is_punctuation(.dot)) return false;
            }
        }

        open += 1;
    }

    assert(open <= value.len);

    if (open + 1 >= value.len) return false;
    if (!value[value.len - 1].is_punctuation(.paren_close)) return false;

    for (value[open + 1 .. value.len - 1]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (!names_no_runtime_value(context, token)) return false;
    }

    return true;
}

fn names_no_runtime_value(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    return switch (token.kind) {
        .number, .string => true,
        .punctuation => token.is_punctuation(.comma),
        .identifier, .keyword => support.is_primitive_type(context, context.text(token)) or
            number_types.converts(context, token),
        .block_end, .block_start, .comment, .newline => false,
    };
}

pub fn is_arithmetic(context: *const Context, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= context.source.len);

    if (context.front.language == .go) return scan.word_in(&arithmetic_go, text);
    if (std.mem.eql(u8, text, matrix_product)) return context.front.language == .python;
    return scan.word_in(&arithmetic, text);
}

fn names_an_error(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);

    const bare = without_comments(value);
    if (bare.len == 0) return false;

    const first = context.text(bare[0]);

    assert(first.len == bare[0].length);

    if (bare.len == 1) {
        if (std.mem.eql(u8, first, "error")) return true;
        if (std.mem.eql(u8, first, "err")) return true;
        if (context.front.language != .go) return false;
        if (!std.mem.startsWith(u8, first, "Err")) return false;
        if (first.len <= 3) return false;
        return std.ascii.isUpper(first[3]);
    }

    switch (context.front.language) {
        .zig => {
            if (bare.len != 3) return false;
            if (!std.mem.eql(u8, first, "error")) return false;
            if (!bare[1].is_punctuation(.dot)) return false;
            return bare[2].kind == .identifier;
        },
        .rust => {
            if (bare.len < 3) return false;
            if (!std.mem.eql(u8, first, "Err")) return false;
            return bare[1].is_punctuation(.paren_open);
        },
        .go => {
            if (bare.len < 3) return false;
            if (!bare[1].is_punctuation(.dot)) return false;
            if (std.mem.eql(u8, first, "errors")) return true;
            return std.mem.eql(u8, first, "fmt");
        },
        else => return false,
    }
}

fn names_a_success_flag(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);

    const bare = without_comments(value);
    if (bare.len != 1) return false;
    if (bare[0].kind != .identifier) return false;
    return std.mem.eql(u8, context.text(bare[0]), success_flag_name);
}

pub fn without_comments(value: []const Token) []const Token {
    assert(value.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (value) |token| {
        if (Token.is_significant(token.kind)) break;

        start += 1;
    }

    var end: usize = value.len;

    for (value[start..]) |_| {
        if (Token.is_significant(value[end - 1].kind)) break;

        end -= 1;
    }

    assert(start <= end);
    assert(end <= value.len);

    return value[start..end];
}

fn is_literal_tokens(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);

    const bare = without_comments(value);
    if (bare.len == 0) return true;
    if (bare.len != 1) return false;

    const token = bare[0];
    const text = context.text(token);

    return switch (token.kind) {
        .number, .string => true,
        else => scan.word_in(&literals, text),
    };
}

fn single_path(name: []const u8) Path {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    var path: Path = .{ .count = 1, .segments = undefined };

    path.segments[0] = name;

    return path;
}

fn is_path_checked(
    context: *const Context,
    block: View,
    path: *const Path,
    window: AssertWindow,
) bool {
    assert(block.category() == .block);
    assert(path.count > 0);
    assert(window.before <= context.source.len);

    return asserted_path(context, block, path, window) or
        guarded_path(context, block, path, window);
}

fn asserted_or_guarded_before_value(
    context: *const Context,
    statement: View,
    value_tokens: []const Token,
) bool {
    assert(statement.span().end() <= context.source.len);
    assert(value_tokens.len <= context.tokens.len);

    const previous = assert_return_value_checks.sibling_statement_previous(
        context,
        statement,
    ) orelse return false;
    const assert_tokens = assert_return_value_checks.standalone_assertion_tokens(
        context,
        previous,
    ) orelse return false;

    return assert_return_value_checks.assertion_mentions_value_name(context, &.{
        .assert_tokens = assert_tokens,
        .value_tokens = value_tokens,
    });
}

fn asserted_or_guarded_before_name(
    context: *const Context,
    statement: View,
    name: []const u8,
) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    const previous = assert_return_value_checks.sibling_statement_previous(
        context,
        statement,
    ) orelse return false;
    const assert_tokens = assert_return_value_checks.standalone_assertion_tokens(
        context,
        previous,
    ) orelse return false;
    const segments = [_][]const u8{name};

    return assert_return_value_checks.mentions_path_tokens(context, assert_tokens, &segments);
}

fn guarded_path(
    context: *const Context,
    block: View,
    path: *const Path,
    window: AssertWindow,
) bool {
    assert(block.category() == .block);
    assert(path.count > 0);

    const owner = context.function_at(block.span().offset);
    const extent = Extent.of(block.span()).clipped(.{ .before = window.before });
    var guards = context.uses().guards(context, path.segments[0], extent);

    for (0..guards.remaining()) |_| {
        const statement = context.view(guards.next() orelse break);
        if (statement.index() <= block.index()) continue;
        if (!covers(.{ .inner = statement.span(), .outer = block.span() })) continue;

        const statement_owner = context.function_at(statement.span().offset);
        if (!same_function(&.{ .left = owner, .right = statement_owner })) continue;

        const span = assert_return_value_languages.guard_condition_span(context, statement) orelse
            continue;

        if (window.after) |after| {
            if (span.end() <= after) continue;
        }

        if (mentions_path(context, context.tokens_in(span), path)) return true;
    }

    return false;
}

fn stripped_type(spelled: []const u8) []const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(spelled);

    for (0..reference_peel_max) |_| {
        if (!std.mem.startsWith(u8, text, "&")) break;

        text = trim_start(text[1..]);

        if (std.mem.startsWith(u8, text, "'")) {
            const index = std.mem.findAny(u8, text, scan.ascii_whitespace) orelse return text;

            text = trim_start(text[index..]);
        }

        if (std.mem.startsWith(u8, text, "mut ")) text = trim_start(text["mut ".len..]);
    }

    assert(text.len <= spelled.len);

    const bang = std.mem.findScalar(u8, text, '!') orelse return text;
    const result = trim_start(text[bang + 1 ..]);

    assert(result.len < text.len);

    return result;
}

pub fn trim_start(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = std.mem.trimStart(u8, text, scan.ascii_whitespace);

    assert(trimmed.len <= text.len);
    if (trimmed.len > 0) assert(!scan.is_ascii_whitespace(trimmed[0]));

    return trimmed;
}

fn asserted_path(
    context: *const Context,
    block: View,
    path: *const Path,
    window: AssertWindow,
) bool {
    assert(block.span().end() <= context.source.len);
    assert(path.count > 0);
    assert(window.before <= context.source.len);

    const span = block.span();
    const owner = context.function_at(span.offset);
    const extent = Extent.of(span).clipped(.{ .after = window.after, .before = window.before });
    var assertions = context.uses().assertions(context, path.segments[0], extent);

    for (0..assertions.remaining()) |_| {
        const index = assertions.next() orelse break;
        if (!asserts(context, index)) continue;

        const token_owner = context.function_at(context.tokens[index].offset);
        if (!same_function(&.{ .left = owner, .right = token_owner })) continue;

        const range = assertion_range(context, index) orelse continue;
        const arguments = context.tokens[range.start..range.end];
        if (mentions_path(context, arguments, path)) return true;

        if (assert_return_value_payload.asserts_a_payload(
            context,
            arguments,
            path,
            window.after,
        )) return true;
    }

    return false;
}

pub fn assertion_range(context: *const Context, index: u32) ?Context.TokenRange {
    assert(index < context.tokens.len);
    assert(asserts(context, index));

    if (context.front.language == .python) {
        const token = context.tokens[index];

        if (std.mem.eql(u8, context.text(token), "assert")) {
            return support.assert_condition(context, index);
        }
    }

    return support.assert_arguments(context, index);
}

fn mentions_path(context: *const Context, tokens: []const Token, path: *const Path) bool {
    assert(tokens.len <= context.tokens.len);
    assert(path.count > 0);
    assert(path.count <= path_segment_count_max);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), path.segments[0])) continue;
        if (preceded_by_member_separator(context, tokens, index)) continue;

        const end = match_path_tail(context, tokens, index, path) orelse continue;

        if (next_significant(tokens, end + 1)) |after| {
            if (tokens[after].is_punctuation(.paren_open)) continue;
            if (tokens[after].is_punctuation(.assign)) continue;
        }

        return true;
    }

    return false;
}

fn preceded_by_member_separator(context: *const Context, tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);
    assert(tokens.len <= context.tokens.len);

    const before = significant_previous(tokens, index) orelse return false;
    if (tokens[before].is_punctuation(.dot)) return true;
    if (context.front.language != .rust) return false;
    if (tokens[before].is_punctuation(.colon)) return true;
    return std.mem.eql(u8, context.text(tokens[before]), "::");
}

fn match_path_tail(
    context: *const Context,
    tokens: []const Token,
    first: usize,
    path: *const Path,
) ?usize {
    assert(first < tokens.len);
    assert(path.count > 0);

    var cursor = first;

    for (1..path.count) |segment| {
        const dot = next_significant(tokens, cursor + 1) orelse return null;
        if (!tokens[dot].is_punctuation(.dot)) return null;

        const next = next_significant(tokens, dot + 1) orelse return null;
        if (tokens[next].kind != .identifier) return null;
        if (!std.mem.eql(u8, context.text(tokens[next]), path.segments[segment])) return null;

        cursor = next;
    }

    assert(cursor >= first);

    return cursor;
}

fn significant_previous(tokens: []const Token, index: usize) ?usize {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < index);

            return cursor;
        }
    }

    return null;
}

fn next_significant(tokens: []const Token, start: usize) ?usize {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[start..], start..) |token, position| {
        if (Token.is_significant(token.kind)) return position;
    }

    return null;
}

pub fn asserts(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.tokens[index].is_keyword(.assert)) return true;
    return context.calls_an_expectation_alias(index);
}

fn expect_count(language: Language, source: []const u8, count: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(count <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != count) findings.print();

    try std.testing.expectEqual(count, findings.count());
}

test "an unasserted return is reported" {
    const source = "fn read(a: u32) -> u32 {\n    let total = 1;\n    return total + a;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "read") != null);
}

test "a hoisted computation is still a computed value" {
    const rust = "fn double(value: u32) -> u32 {\n    let doubled = value * 2;\n\n    return " ++
        "doubled;\n}\n";

    try expect_count(.rust, rust, 1);

    const tail = "fn double(value: u32) -> u32 {\n    let doubled = value * 2;\n\n    " ++
        "doubled\n}\n";

    try expect_count(.rust, tail, 1);

    const go = "package main\n\nfunc double(value int) int {\n\tdoubled := value * 2\n\n\t" ++
        "return doubled\n}\n";

    try expect_count(.go, go, 1);

    const python = "def double(value):\n    doubled = value * 2\n    return doubled\n";

    try expect_count(.python, python, 1);
}

test "a computation bound after the return does not feed it" {
    const later = "def tick():\n    nonlocal time\n    try:\n        return time\n" ++
        "    finally:\n        time = time + 1.0\n";

    const earlier = "def tick():\n    time = start + 1.0\n    return time\n";

    try testing.expect_quiet(@This(), .python, later);
    try expect_count(.python, earlier, 1);
}

test "a forwarded parameter is not computed" {
    const source =
        "fn same(value: u32) -> u32 {\n    let held = value;\n\n    return held;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a javascript function returning a computed value is reported" {
    const source = "function double(value) {\n    return value * 2;\n}\n";

    try expect_count(.javascript, source, 1);

    const asserted_source = "function double(value) {\n    const result = value * 2;\n\n    " ++
        "assert(result >= value);\n\n    return result;\n}\n";

    try testing.expect_quiet(@This(), .javascript, asserted_source);
}

test "a returned function or literal is not a computed value" {
    const closure = "function make(scale) {\n    return (value) => value * scale;\n}\n";

    try testing.expect_quiet(@This(), .javascript, closure);

    const object = "function make(scale) {\n    return { doubled: scale * 2 };\n}\n";

    try testing.expect_quiet(@This(), .javascript, object);
    try testing.expect_quiet(@This(), .python, "def make(scale):\n    return [scale * 2]\n");
}

test "a negated constant is a sentinel rather than a computed value" {
    const source = "fn floor(x: f64) f64 {\n    if (x == 0.0) return -std.math.inf(f64);\n\n" ++
        "    return -x;\n}\n";

    try expect_count(.zig, source, 1);
}

test "an expression bodied arrow function is a return site" {
    try expect_count(.javascript, "const double = (value) => value * 2;\n", 1);
}

test "parentheses around a returned composite literal leave it a literal" {
    const plain = "const plain = (element) => ({ label: (element.children[0] as Text).value });\n";
    const made = "const made = (count) => ({ label: count * 2 });\n";
    const nested = "const nested = (count) => (({ label: count * 2 }));\n";
    const listed = "const listed = (count) => [count * 2];\n";
    const returned = "function made(count) {\n    return ({ label: count * 2 });\n}\n";

    try testing.expect_quiet(@This(), .typescript, plain);
    try testing.expect_quiet(@This(), .typescript, made);
    try testing.expect_quiet(@This(), .javascript, made);
    try testing.expect_quiet(@This(), .javascript, nested);
    try testing.expect_quiet(@This(), .javascript, listed);
    try testing.expect_quiet(@This(), .typescript, returned);
    try testing.expect_quiet(@This(), .python, "pair = lambda value: (value, value * 2)\n");
}

test "an arrow that returns a parenthesized computation still reports" {
    const doubled = "const double = (value) => (value * 2);\n";
    const member = "const first = (value) => ({ a: value }).a * 2;\n";
    const cast = "const pick = (element) => ((element.children[0] as Text).value * 2);\n";

    try expect_count(.javascript, doubled, 1);
    try expect_count(.typescript, doubled, 1);
    try expect_count(.javascript, member, 1);
    try expect_count(.typescript, member, 1);
    try expect_count(.typescript, cast, 1);
}

test "a value that only starts with a literal is judged as the expression it is" {
    const repeated = "op = lambda s: [\"color: red;\"] * len(s)\n";

    const joined = "def key(i):\n    return (\n        [i.name]\n        + sorted(i.items)\n" ++
        "    )\n";

    const elapsed = "function elapsed(start) {\n    return new Date().getTime() - start;\n}\n";
    const decoded = "const decode = (seconds) => new Date(seconds * 1000);\n";

    try expect_count(.python, repeated, 1);
    try expect_count(.python, joined, 1);
    try expect_count(.javascript, elapsed, 1);
    try expect_count(.typescript, elapsed, 1);
    try testing.expect_quiet(@This(), .javascript, decoded);
}

test "a type assertion on a composite literal leaves it a literal" {
    const boxed = "function make(count: number) {\n    return new Box({ count }) as any;\n}\n";
    const pair = "function pair(count: number) {\n    return [count, count * 2] as const;\n}\n";
    const shaped = "const shape = (count: number) => ({ count: count * 2 }) satisfies Shape;\n";

    try testing.expect_quiet(@This(), .typescript, boxed);
    try testing.expect_quiet(@This(), .typescript, pair);
    try testing.expect_quiet(@This(), .typescript, shaped);
}

test "a javascript sequence returns its last element" {
    const pushed = "const add = (list, value) => (list.push(value * 2), list);\n";
    const shifted = "function shift(count) {\n    return (count + 1, count);\n}\n";
    const labelled = "function label(count) {\n    return (log(count), { label: count * 2 });\n}\n";
    const sequenced = "const sequenced = (value) => (value, value * 2);\n";
    const returned = "function sequence(count) {\n    return (count, count * 2);\n}\n";

    try testing.expect_quiet(@This(), .javascript, pushed);
    try testing.expect_quiet(@This(), .typescript, pushed);
    try testing.expect_quiet(@This(), .javascript, shifted);
    try testing.expect_quiet(@This(), .typescript, labelled);
    try expect_count(.javascript, sequenced, 1);
    try expect_count(.typescript, sequenced, 1);
    try expect_count(.javascript, returned, 1);
    try expect_count(.typescript, returned, 1);
    try testing.expect_quiet(@This(), .python, "def pair(value):\n    return (value + 1, value)\n");
}

test "a wrapped numeric return type is numeric" {
    const rust = "fn read(a: u32) -> Option<u32> {\n    return Some(a * 2);\n}\n";

    try expect_count(.rust, rust, 1);
    try expect_count(.zig, "fn read(a: u32) !u32 {\n    return a * 2;\n}\n", 1);

    const typescript = "function read(a: number): number | null {\n    return a * 2;\n}\n";

    try expect_count(.typescript, typescript, 1);
}

test "a braceless zig branch holds a return site" {
    const source = "fn scan(count: usize, other: usize) usize {\n    if (count > other) " ++
        "return count + 3;\n\n    return count + other;\n}\n";

    try expect_count(.zig, source, 2);
}

test "a zig switch prong holds a return site" {
    const source = "fn pick(kind: u8, other: usize) usize {\n    switch (kind) {\n        0 " ++
        "=> return other + 1,\n        else => return other + 2,\n    }\n}\n";

    try expect_count(.zig, source, 2);
}

test "a trailing comment does not make a literal a value" {
    const source =
        "def choose(flag):\n    if flag:\n        return False  # only one\n    return 1\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a block tail is judged by its own tail" {
    const source = "fn as_u32(value: usize) -> u32 {\n    #[cfg(debug_assertions)]\n    {\n" ++
        "        u32::try_from(value).expect(\"overflow\")\n    }\n" ++
        "    #[cfg(not(debug_assertions))]\n    {\n        value as u32\n    }\n}\n\n" ++
        "fn plain(value: usize) -> usize {\n    {\n        value\n    }\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 8, 9 }});
}

test "a returned tuple is a composite literal" {
    const source = "fn f(x: u32, slope: f32) -> (f32, f32) {\n" ++
        "    (x as f32, (slope * x as f32) as f32)\n}\n\nfn g(a: u32, b: u32) -> (u32, u32) {\n" ++
        "    return (a + 1, b * 2);\n}\n\nfn h(a: u32, b: u32) -> u32 {\n    (a + 1) * b\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 10, 5 }});
}

test "an assertion above a blank line covers the tail" {
    const source = "fn pair(value: u32) -> Option<(u32, u32)> {\n    assert!(value < 3);\n\n    " ++
        "Some((value, value + 1))\n}\n";

    const bare = "fn pair(value: u32) -> Option<(u32, u32)> {\n    let held = value;\n\n    " ++
        "Some((held, value + 1))\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, bare, 1);
}

test "a returned go closure keeps its own returns" {
    const source = "func Minimum(n int) int {\n\tinner := func() int {\n\t\treturn n + 1\n\t" ++
        "}\n\t_ = inner\n\treturn n + 2\n}\n";

    try expect_count(.go, source, 2);
}

test "a rust tail expression is a return site" {
    const source = "fn read(a: u32) -> u32 {\n    let base = 1;\n    compute() + a + base\n}\n";

    try expect_count(.rust, source, 1);
}

test "a tail declaration is not a return site" {
    try testing.expect_quiet(@This(), .rust, "fn read() -> u32 {\n    let total = 1;\n}\n");
}

test "a non numeric return type is quiet" {
    const source = "fn read() -> Reader {\n    let total = 1;\n    return total;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a literal return is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn read() -> u32 {\n    return 0;\n}\n");
}

test "an asserted return is quiet" {
    const source = "fn read() -> u32 {\n    let total = 1;\n    assert!(total > 0);\n" ++
        "return total;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a multi value return checks every value" {
    const source = "func read(a int, b int) int {\n\tassert(a > 0)\n\tx := 1\n" ++
        "\t_ = x\n\treturn a + b\n}\n";

    try expect_count(.go, source, 1);
}

test "a multi value return with every value asserted is quiet" {
    const source = "func read(a int, b int) (int, int) {\n\tassert(a > 0)\n" ++
        "\tassert(b > 0)\n\tx := 1\n\t_ = x\n\treturn a, b\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a multi value return whose last value is the ok flag is fallible" {
    const source = "package p\n\nget :: proc(b: []byte) -> (f64, bool) {\n" ++
        "\tv, ok := read(b)\n\treturn transmute(f64)v + 1, ok\n}\n\n" ++
        "done :: proc(b: []byte) -> (f64, bool) {\n\tv, finished := read(b)\n" ++
        "\treturn transmute(f64)v + 1, finished\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 10, 2 }});
}

test "a call is one unasserted value however many arguments it takes" {
    const source = "func read(a int) int {\n\tassert(a > 0)\n\tx := 1\n\t_ = x\n" ++
        "\treturn f(a, 1) + 1\n}\n";

    try expect_count(.go, source, 1);
}

test "a leading comment does not make a value unreadable" {
    const source = "def choose(flag):\n    if flag:\n        return  # only one\n    return 1\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a comment before a returned literal is not part of it" {
    const source = "fn read(sector: u32) -> u32 {\n    let value = sector;\n    return /* " ++
        "note */ 0;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an assertion on the line before checks an expression return" {
    const asserted_source =
        "fn read(sector: u32) -> u32 {\n    assert!(sector > 0);\n    return sector + 1;\n}\n";

    try testing.expect_quiet(@This(), .rust, asserted_source);

    const bare = "fn read(sector: u32) -> u32 {\n    let value = sector + 1;\n    return " ++
        "value + 1;\n}\n";

    try expect_count(.rust, bare, 1);
}

test "an assertion in a nested block still precedes the return" {
    const python = "def read(sector):\n    if sector > 0:\n        assert sector > 0\n    " ++
        "return sector + 1\n";

    try testing.expect_quiet(@This(), .python, python);

    const rust = "fn read(sector: u32) -> u32 {\n    if sector > 0 {\n        assert!(sector " ++
        "> 0);\n    }\n    return sector + 1;\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
}

test "a checked tail expression is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn helper() -> u32 {\n    0\n}\n");
}

test "a macro invocation is not a tail expression" {
    try testing.expect_quiet(@This(), .rust, "fn helper() -> String {\n    format!(\"x\")\n}\n");
}

test "a fused operator still computes the value" {
    try expect_count(.python, "def power(base):\n    return base ** 2\n", 1);
    try expect_count(.python, "def half(value):\n    return value // 2\n", 1);
    try expect_count(.javascript, "function next(count) {\n    return count++;\n}\n", 1);
    try expect_count(.odin, "floor :: proc(a: int) -> int {\n\treturn a %% 2\n}\n", 1);
    try expect_count(.zig, "fn saturate(a: u32) u32 {\n    return a +| 1;\n}\n", 1);
}

test "a left or a right shift computes the value" {
    const go = "package main\n\nfunc grow(a int) int {\n\treturn a << 2\n}\n";
    const go_right = "package main\n\nfunc shrink(a int) int {\n\treturn a >> 2\n}\n";

    try expect_count(.go, go, 1);
    try expect_count(.go, go_right, 1);
    try expect_count(.python, "def shrink(value):\n    return value >> 2\n", 1);
}

test "a cast inside a template substitution is computed" {
    const source = "function read(value: number): number {\n    return Number(`${value as " ++
        "number}`);\n}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 2, 5 }});
}

test "a dereference or a jsx element is not computed" {
    const load = "fn load(a: *const u32) u32 {\n    return a.*;\n}\n";
    const prose = "function Empty() {\n    return <>No errors found.</>;\n}\n";
    const badge = "function Badge(run) {\n    return <Outcome run={run} />;\n}\n";

    try testing.expect_quiet(@This(), .zig, load);
    try testing.expect_quiet(@This(), .javascript, prose);
    try testing.expect_quiet(@This(), .javascript, badge);
}

test "arithmetic inside a closure argument belongs to the closure" {
    const mapped = "pub fn ceiling(value: &str, index: usize) -> usize {\n" ++
        "    value.chars().position(|held| held == 'a').map_or(index, |at| at + index)\n}\n";

    const cast = "fn column(held: Option<u32>) -> usize {\n" ++
        "    held.map_or(1, |column| column as usize)\n}\n";

    const keyed = "def last(values: list[int]) -> int:\n" ++
        "    return max(values, key=lambda value: value * 2)\n";

    const script = "function total(values) {\n" ++
        "    return values.reduce((sum, value) => sum + value, 0);\n}\n";

    const outside = "fn column(held: Option<u32>, base: usize) -> usize {\n" ++
        "    held.map_or(1, |column| column as usize) + base\n}\n";

    const wrapped = "fn index(at: usize) -> Option<usize> {\n" ++
        "    Some(at + 1)\n}\n";

    try testing.expect_quiet(@This(), .rust, mapped);
    try testing.expect_quiet(@This(), .rust, cast);
    try testing.expect_quiet(@This(), .python, keyed);
    try testing.expect_quiet(@This(), .javascript, script);
    try expect_count(.rust, outside, 1);
    try expect_count(.rust, wrapped, 1);
}

test "arithmetic that decides a condition is not the returned value" {
    const chosen = "fn classify(&self, idx: usize) -> Option<usize> {\n" ++
        "    (idx != self.len() - 1).then_some(idx)\n}\n";

    const branch = "fn pick(a: u32, b: u32) u32 {\n    return if (a % 2 == 0) a else b;\n}\n";
    const judged = "def is_even(value):\n    return value % 2 == 0\n";

    const summed = "fn pick(a: u32, b: u32) u32 {\n" ++
        "    return if (a == 0) a + 1 else b;\n}\n";

    const rust_branch = "fn pick(a: u32, b: u32) -> u32 {\n" ++
        "    return if b == 2 { a + 1 } else { b };\n}\n";

    const generic = "fn pick(a: usize) -> usize {\n" ++
        "    (size_of::<u32>() + a)\n}\n";

    try testing.expect_quiet(@This(), .rust, chosen);
    try testing.expect_quiet(@This(), .zig, branch);
    try testing.expect_quiet(@This(), .python, judged);
    try expect_count(.zig, summed, 1);
    try expect_count(.rust, rust_branch, 1);
    try expect_count(.rust, generic, 1);
}

test "a cast to a pointer computes no number" {
    const read = "fn load(&self) -> usize {\n" ++
        "    unsafe { core::ptr::read(self.inner.get() as *const usize) }\n}\n";

    const coerced = "fn load(bytes: [*]const u8) u32 {\n" ++
        "    return @as(*const u32, @ptrCast(@alignCast(bytes))).*;\n}\n";

    const number = "fn load(held: u32) -> usize {\n    unsafe { held as usize }\n}\n";

    try testing.expect_quiet(@This(), .rust, read);
    try testing.expect_quiet(@This(), .zig, coerced);
    try expect_count(.rust, number, 1);
}

test "a prefix star dereferences rather than multiplies" {
    const sources = [_]struct { Language, []const u8 }{
        .{ .rust, "fn size(&self) -> Option<usize> {\n    (**self).size()\n}\n" },
        .{ .rust, "fn count(&self, id: &str) -> u8 {\n    *self.get(id).unwrap_or(&0)\n}\n" },
        .{ .go, "func load(a *int) int {\n\treturn *a\n}\n" },
        .{ .python, "def total(*values) -> int:\n    return sum(*values)\n" },
    };

    for (sources) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }
}

test "arithmetic on literals alone computes nothing" {
    const sources = [_]struct { Language, []const u8 }{
        .{
            .rust,
            "fn capacity(&self) -> usize {\n    self.capacity.unwrap_or(2 * (1 << 20))\n}\n",
        },
        .{ .rust, "fn limit(&self) -> Option<usize> {\n    Some(40 * (1 << 10))\n}\n" },
    };

    for (sources) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }
}

test "arithmetic that reaches a name through a group or a call computes the value" {
    try expect_count(.rust, "fn scale(a: u32) -> u32 {\n    (a + 1) * 2\n}\n", 1);
    try expect_count(.rust, "fn tail(v: &[u8]) -> usize {\n    v.len() - 1\n}\n", 1);
    try expect_count(.rust, "fn shift(n: u32) -> u32 {\n    2 + n\n}\n", 1);
    try expect_count(.rust, "fn wrap(a: &[u32]) -> u32 {\n    a[0] * 2\n}\n", 1);
    try expect_count(.rust, "fn flip(a: i32) -> i32 {\n    2 * -a\n}\n", 1);
}

test "arithmetic on a receiver or an unwrapped value computes the value" {
    const total = "fn total(&self) -> usize {\n    self.a.len()\n        + self.b\n}\n";

    try expect_count(.zig, "fn bump(blah: ?u32) u32 {\n    return blah.? + 1;\n}\n", 1);
    try expect_count(.rust, total, 1);
    try expect_count(.javascript, "function count() {\n    return 1 + this.count;\n}\n", 1);
}

test "a force unwrap after a call or spelled with a space computes the value" {
    try expect_count(.zig, "fn called() u32 {\n    return held().? + 1;\n}\n", 1);
    try expect_count(.zig, "fn spaced(blah: ?u32) u32 {\n    return blah. ? + 1;\n}\n", 1);
}

test "a star between two values multiplies" {
    try expect_count(.rust, "fn scale(a: &u32, b: u32) -> u32 {\n    *a * b\n}\n", 1);
    try expect_count(.rust, "fn scale(a: u32, b: &u32) -> u32 {\n    a * *b\n}\n", 1);
    try expect_count(.python, "def square(value) -> int:\n    return value ** 2\n", 1);
}

test "a python bare tuple is a composite literal" {
    const source = "def search(name):\n    return \"%s__iexact\" % name, None\n\n\n" ++
        "def pair(count):\n    return count + 1, None\n\n\n" ++
        "def total(count):\n    return count + 1\n";

    try expect_count(.python, source, 1);
}

test "a python raise guard before a return checks the value" {
    const source = "def double(value: int) -> int:\n    result = value * 2\n\n" ++
        "    if result <= 0:\n        raise ValueError('result')\n\n    return result\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python raise guard elsewhere in the body checks the name it mentions" {
    const source = "def double(value: int) -> int:\n    result = value * 2\n\n" ++
        "    if result <= 0:\n        raise ValueError('result')\n\n    log(result)\n\n" ++
        "    return result\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python nested raise guard before a return checks the value" {
    const source = "def read():\n    result = compute()\n\n    if result is not None:\n" ++
        "        if result <= 0:\n            raise ValueError('result')\n\n    return result\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python branch with an else before a return is not a guard" {
    const source = "def double(value: int) -> int:\n    result = value * 2\n\n" ++
        "    if result <= 0:\n        raise ValueError('result')\n    else:\n" ++
        "        log(result)\n\n" ++
        "    return result\n";

    try expect_count(.python, source, 1);
}

test "a loop variable stepped past its bound computes a value" {
    const scanned = "package ansi\n\nfunc match(s string) int {\n\ti := 2\n" ++
        "\tfor ; i < len(s); i++ {\n\t\tif s[i] == 'm' {\n\t\t\treturn i + 1\n\t\t}\n\t}\n" ++
        "\treturn -1\n}\n";

    const held = "package ansi\n\nfunc find(s string) int {\n\ti := 2\n" ++
        "\tfor ; i < len(s); i++ {\n\t\tif s[i] == 'm' {\n\t\t\treturn i\n\t\t}\n\t}\n" ++
        "\treturn -1\n}\n";

    try expect_count(.go, scanned, 1);
    try testing.expect_quiet(@This(), .go, held);
}

test "a cast of a loop capture or a checked name stepped by a literal restates its bound" {
    const capture = "pub fn first_space(text: []const u8) ?u32 {\n" ++
        "    assert(text.len <= std.math.maxInt(u32));\n\n" ++
        "    for (text, 0..) |byte, index| {\n" ++
        "        if (byte == ' ') return @intCast(index);\n    }\n\n    return null;\n}\n";

    const counter = "pub fn find(text: []const u8, wanted: u8) ?u32 {\n" ++
        "    var index: u32 = 0;\n\n" ++
        "    while (index < text.len) : (index += 1) {\n" ++
        "        if (text[index] == wanted) return index;\n    }\n\n    return null;\n}\n";

    const advanced = "pub fn advanced(columns: u32, byte: u8) u32 {\n" ++
        "    assert(columns < std.math.maxInt(u32));\n\n" ++
        "    if (byte & 0xc0 == 0x80) return columns;\n    return columns + 1;\n}\n";

    const lead = "pub fn lead(tokens: []const u8, index: u32) ?u32 {\n" ++
        "    assert(index < tokens.len);\n\n    if (index > 0) {\n" ++
        "        if (tokens[index - 1] == '&') return index - 1;\n    }\n\n    return null;\n}\n";

    const before = "pub fn before(tokens: []const u8, after: u32) ?u32 {\n" ++
        "    assert(after <= tokens.len);\n\n    if (after == 0) return null;\n" ++
        "    return @intCast(after - 1);\n}\n";

    try testing.expect_quiet(@This(), .zig, capture);
    try testing.expect_quiet(@This(), .zig, counter);
    try testing.expect_quiet(@This(), .zig, advanced);
    try testing.expect_quiet(@This(), .zig, lead);
    try testing.expect_quiet(@This(), .zig, before);
}

test "an unchecked name or a product of a checked one still computes the value" {
    const bare = "pub fn bump(columns: u32) u32 {\n    return columns + 1;\n}\n";

    const product = "pub fn double(columns: u32) u32 {\n    assert(columns < 10);\n" ++
        "    log(columns);\n\n    return columns * 2;\n}\n";

    const scaled = "pub fn scaled(text: []const u8) ?u32 {\n" ++
        "    for (text, 0..) |byte, index| {\n" ++
        "        if (byte == ' ') return @intCast(index * 2);\n    }\n\n    return null;\n}\n";

    try expect_count(.zig, bare, 1);
    try expect_count(.zig, product, 1);
    try expect_count(.zig, scaled, 1);
}

test "arithmetic inside an index reads an element rather than computing the value" {
    const bound = "pub fn last_byte(text: []const u8) u8 {\n    assert(text.len > 1);\n\n" ++
        "    const before = text[text.len - 2];\n\n    return before;\n}\n";

    const direct = "pub fn last_byte(text: []const u8) u8 {\n" ++
        "    return text[text.len - 2];\n}\n";

    const product = "fn wrap(a: []const u32, i: u32) u32 {\n    return a[i + 1] * 2;\n}\n";

    try testing.expect_quiet(@This(), .zig, bound);
    try testing.expect_quiet(@This(), .zig, direct);
    try testing.expect_quiet(@This(), .python, "def after(xs, i):\n    return xs[i + 1]\n");
    try expect_count(.zig, product, 1);
}

test "a python decimal, fraction, or complex return type is numeric" {
    const decimal = "from decimal import Decimal\n\n\nclass Line(models.Model):\n" ++
        "    def total(self) -> Decimal:\n        return self.price * self.quantity\n";

    const sources = [_][]const u8{
        decimal,
        "def ratio(a, b) -> Fraction:\n    return a / b\n",
        "def root(a) -> complex:\n    return a * 1j\n",
        "def total(a) -> decimal.Decimal:\n    return a * 2\n",
        "def total(a) -> Optional[Decimal]:\n    return a * 2\n",
        "def total(a) -> numbers.Real:\n    return a * 2\n",
    };

    for (sources) |source| {
        try expect_count(.python, source, 1);
    }

    try testing.expect_quiet(@This(), .python, "def name(a) -> str:\n    return a * 2\n");
}

test "a zig arbitrary width, c, comptime, or aliased numeric return type is numeric" {
    const sources = [_][]const u8{
        "pub fn c(v: u7) u7 {\n    return v + 1;\n}\n",
        "pub fn c(v: u1) u1 {\n    return v + 1;\n}\n",
        "pub fn c(v: i5) i5 {\n    return v + 1;\n}\n",
        "pub fn c(v: c_short) c_short {\n    return v + 1;\n}\n",
        "pub fn c(v: c_ushort) c_ushort {\n    return v + 1;\n}\n",
        "pub fn c(v: c_longlong) c_longlong {\n    return v + 1;\n}\n",
        "pub fn c(comptime v: comptime_int) comptime_int {\n    return v + 1;\n}\n",
        "pub fn c(comptime v: comptime_float) comptime_float {\n    return v * 2;\n}\n",
        "const Count = u32;\n\npub fn a(v: u32) Count {\n    return v + 1;\n}\n",
        "const Count = u32;\nconst Total = Count;\n\n" ++
            "pub fn a(v: u32) ?Total {\n    return v + 1;\n}\n",
    };

    for (sources) |source| {
        try expect_count(.zig, source, 1);
    }

    const text = "const Text = []const u8;\n\npub fn a(v: Text) Text {\n    return v[1..];\n}\n";
    const node = "pub fn a(v: u32) Node {\n    return .{ .value = v + 1 };\n}\n";

    try testing.expect_quiet(@This(), .zig, text);
    try testing.expect_quiet(@This(), .zig, node);
}

test "a returned lambda binding is a returned function" {
    const python = "def lam_bound():\n    double = lambda v: v * 2\n    return double\n";

    const javascript = "function make() {\n    const double = (v) => v * 2;\n" ++
        "    return double;\n}\n";

    try expect_count(.python, python, 1);
    try expect_count(.javascript, javascript, 1);
}

test "a name computed by augmented assignment or a walrus is a computed value" {
    const accumulated = "def total(xs):\n    total = 0\n    for v in xs:\n        total += v\n" ++
        "    return total\n";

    const walrus = "def double(x):\n    if (y := x * 2) > 0:\n        return y\n    return 0\n";

    const zig = "pub fn total(xs: []const u32) u32 {\n    var sum: u32 = 0;\n\n" ++
        "    for (xs) |x| sum += x;\n\n    return sum;\n}\n";

    const go = "package main\n\nfunc total(xs []int) int {\n\tsum := 0\n\tfor _, x := range xs " ++
        "{\n\t\tsum += x\n\t}\n\treturn sum\n}\n";

    const counted = "package main\n\nfunc count(xs []int) int {\n\tn := 0\n\tfor range xs " ++
        "{\n\t\tn++\n\t}\n\treturn n\n}\n";

    const shifted = "fn halve(mut x: u32) -> u32 {\n    x >>= 1;\n    x\n}\n";

    try expect_count(.python, accumulated, 1);
    try expect_count(.python, walrus, 1);
    try expect_count(.zig, zig, 1);
    try expect_count(.go, go, 1);
    try expect_count(.go, counted, 1);
    try expect_count(.rust, shifted, 1);
    try testing.expect_quiet(@This(), .python, "def same(x):\n    y = x\n    return y\n");
}

test "a shift, a matrix product, or a bitwise operator computes the value" {
    const sources = [_]struct { Language, []const u8 }{
        .{ .python, "def f(x):\n    return x @ x\n" },
        .{ .python, "def f(x):\n    return x << 1\n" },
        .{ .python, "def f(x):\n    return x >> 1\n" },
        .{ .python, "def f(x):\n    return x & 0xff\n" },
        .{ .zig, "pub fn shl(v: u32) u32 {\n    return v << 1;\n}\n" },
        .{ .zig, "pub fn shr(v: u32) u32 {\n    return v >> 1;\n}\n" },
        .{ .zig, "pub fn low(v: u32) u32 {\n    return v & 0xff;\n}\n" },
        .{ .rust, "fn shr(a: u32) -> u32 {\n    a >> 1\n}\n" },
        .{ .rust, "fn shl(a: u32) -> u32 {\n    (a << 2) >> 1\n}\n" },
        .{ .typescript, "function f(a: number): number {\n    return a >>> 1;\n}\n" },
        .{ .go, "package main\n\nfunc clear(a int) int {\n\treturn a &^ 1\n}\n" },
        .{ .rust, "fn low(v: &u32) -> u32 {\n    *v & 0xff\n}\n" },
        .{ .zig, "pub fn join(high: u32, low: u32) u32 {\n    return high | low;\n}\n" },
    };

    for (sources) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "a generic closer, a capture, a closure, or a dereference is no operator" {
    const sources = [_]struct { Language, []const u8 }{
        .{ .rust, "fn f(&self) -> u32 {\n    self.get::<Vec<Vec<u32>>>().len()\n}\n" },
        .{ .rust, "fn f(v: &[u32]) -> u32 {\n    v.iter().map(|x| x).sum()\n}\n" },
        .{ .rust, "fn f(v: &[u32]) -> &u32 {\n    return &v[0];\n}\n" },
        .{ .zig, "pub fn f(v: ?u32) u32 {\n    return if (v) |held| held else 0;\n}\n" },
        .{
            .zig,
            "pub fn f(v: Kind) u32 {\n    return switch (v) {\n" ++
                "        .a => |held| held,\n        else => 0,\n    };\n}\n",
        },
        .{ .zig, "pub fn f() u32 {\n    return parse() catch |err| fallback(err);\n}\n" },
        .{ .zig, "pub fn f(v: []const u32) u32 {\n    return first(&v[0]);\n}\n" },
        .{ .odin, "f :: proc(p: ^int) -> int {\n\treturn p^\n}\n" },
        .{ .go, "package main\n\nfunc f(a int) *int {\n\treturn &a\n}\n" },
    };

    for (sources) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }
}

test "a zig division, modulo, or shift builtin computes the value" {
    const sources = [_][]const u8{
        "pub fn f(v: u32) u32 {\n    return @divTrunc(v, 2);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @divFloor(v, 2);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @divExact(v, 2);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @divCeil(v, 2);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @mod(v, 3);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @rem(v, 3);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @shlExact(v, 1);\n}\n",
        "pub fn f(v: u32) u32 {\n    return @shrExact(v, 1);\n}\n",
        "pub fn f(v: u32) u32 {\n    const half = @divFloor(v, 2);\n\n    return half;\n}\n",
    };

    for (sources) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "a zig assertion called through a renamed alias asserts the return value" {
    const renamed = "const std = @import(\"std\");\nconst check = std.debug.assert;\n\n" ++
        "fn next(x: u32) u32 {\n    const y = x + 1;\n    check(y > 0);\n    return y;\n}\n";

    const before = "const std = @import(\"std\");\nconst check = std.debug.assert;\n\n" ++
        "fn next(x: u32) u32 {\n    check(x < 10);\n    return x + 1;\n}\n";

    const unrelated = "const check = validate;\n\nfn validate(condition: bool) void {\n" ++
        "    _ = condition;\n}\n\nfn next(x: u32) u32 {\n    const y = x + 1;\n" ++
        "    check(y > 0);\n    return y;\n}\n";

    try testing.expect_quiet(@This(), .zig, renamed);
    try testing.expect_quiet(@This(), .zig, before);
    try expect_count(.zig, unrelated, 1);
}

test "a python assert or qualified zig assertion anywhere in the body checks the return" {
    const py_assert = "def double(x):\n    total = x * 2\n    assert total > 0\n" ++
        "    log(total)\n    return total\n";

    const py_method = "class Case:\n    def run(self, x):\n        total = x * 2\n" ++
        "        self.assertEqual(total, 2)\n        log(total)\n        return total\n";

    const py_stepped = "def next(x):\n    assert x < 10\n    log(x)\n    return x + 1\n";

    const zig_debug = "fn next(x: u32) u32 {\n    const y = x + 1;\n" ++
        "    std.debug." ++ "assert(y > x);\n    log(y);\n    return y;\n}\n";

    const zig_expect = "fn next(x: u32) u32 {\n    const y = x + 1;\n" ++
        "    testing.expect(y > x);\n    log(y);\n    return y;\n}\n";

    const py_other = "def double(x, other):\n    total = x * 2\n    assert other > 0\n" ++
        "    log(total)\n    return total\n";

    const py_message = "def double(x, other):\n    total = x * 2\n" ++
        "    assert other > 0, total\n    log(total)\n    return total\n";

    const zig_other = "fn next(x: u32, other: u32) u32 {\n    const y = x + 1;\n" ++
        "    std.debug." ++ "assert(other > 0);\n    log(y);\n    return y;\n}\n";

    try testing.expect_quiet(@This(), .python, py_assert);
    try testing.expect_quiet(@This(), .python, py_method);
    try testing.expect_quiet(@This(), .python, py_stepped);
    try testing.expect_quiet(@This(), .zig, zig_debug);
    try testing.expect_quiet(@This(), .zig, zig_expect);
    try expect_count(.python, py_other, 1);
    try expect_count(.python, py_message, 1);
    try expect_count(.zig, zig_other, 1);
}

test "an adjacent assertion behind a comment or brace still checks the return" {
    const zig_between = "fn next(x: u32) u32 {\n    assert(x < 10);\n    // checked\n" ++
        "    return x * 2;\n}\n";

    const zig_trailing = "fn next(x: u32) u32 {\n    assert(x < 10); // checked\n" ++
        "    return x * 2;\n}\n";

    const zig_struct = "fn next(pair: Pair) u32 {\n" ++
        "    assert(std.meta.eql(pair, .{ .a = 1 }));\n    return pair.a * 2;\n}\n";

    const zig_switch = "fn next(kind: Kind, x: u32) u32 {\n" ++
        "    assert(switch (kind) { .a => x > 0, .b => x > 1 });\n    return x * 2;\n}\n";

    const py_between = "def next(x):\n    assert x < 10\n    # checked\n    return x * 2\n";
    const py_trailing = "def next(x):\n    assert x < 10  # checked\n    return x * 2\n";
    const zig_call = "fn next(x: u32) u32 {\n    log(x);\n    // note\n    return x * 2;\n}\n";
    const py_call = "def next(x):\n    log(x)\n    # note\n    return x * 2\n";

    try testing.expect_quiet(@This(), .zig, zig_between);
    try testing.expect_quiet(@This(), .zig, zig_trailing);
    try testing.expect_quiet(@This(), .zig, zig_struct);
    try testing.expect_quiet(@This(), .zig, zig_switch);
    try testing.expect_quiet(@This(), .python, py_between);
    try testing.expect_quiet(@This(), .python, py_trailing);
    try expect_count(.zig, zig_call, 1);
    try expect_count(.python, py_call, 1);
}

test "zig 0.17 cast builtins compute the returned value" {
    const sources = [_][]const u8{
        "fn tag(kind: Kind) u8 {\n    return @backingInt(kind);\n}\n",
        "fn narrow(x: f64) f32 {\n    return @floatCast(x);\n}\n",
        "fn decode(x: u8) u8 {\n    return @fromBackingInt(x);\n}\n",
        "fn code(err: anyerror) u16 {\n    return @intFromError(err);\n}\n",
        "fn bound(kind: Kind) u8 {\n    const n = @backingInt(kind);\n    return n;\n}\n",
    };

    for (sources) |source| {
        try expect_count(.zig, source, 1);
    }

    const asserted = "fn tag(kind: Kind) u8 {\n    const n = @backingInt(kind);\n" ++
        "    assert(n < 4);\n    return n;\n}\n";

    try testing.expect_quiet(@This(), .zig, asserted);
}

test "a zig function with a calling convention, alignment, or linksection is checked" {
    const sources = [_][]const u8{
        "export fn f(x: u32) callconv(.c) u32 {\n    return x * 2;\n}\n",
        "fn f(x: u32) align(4) u32 {\n    return x * 2;\n}\n",
        "fn f(x: u32) linksection(\".text\") u32 {\n    return x * 2;\n}\n",
        "fn f(x: u32) align(4) callconv(.c) !u32 {\n    return x * 2;\n}\n",
    };

    for (sources) |source| {
        try expect_count(.zig, source, 1);
    }

    const void_fn = "export fn f(x: u32) callconv(.c) void {\n    _ = x;\n}\n";
    const bare_fn = "export fn f(x: u32) callconv(.c) u32 {\n    return x;\n}\n";

    try testing.expect_quiet(@This(), .zig, void_fn);
    try testing.expect_quiet(@This(), .zig, bare_fn);
}

test "a plain assignment to a returned variable computes the value" {
    const plain = "fn add(x: u32) u32 {\n    var y: u32 = 0;\n    y = y + x;\n    return y;\n}\n";

    const branched = "fn pick(x: u32, cond: bool) u32 {\n    var y: u32 = 0;\n" ++
        "    if (cond) {\n        y = x + 1;\n    } else {\n        y = x + 2;\n    }\n" ++
        "    return y;\n}\n";

    const braceless = "fn pick(x: u32, cond: bool) u32 {\n    var y: u32 = 0;\n" ++
        "    if (cond) y = x + 1 else y = x + 2;\n    return y;\n}\n";

    const rust = "fn add(x: u32) -> u32 {\n    let mut y = 0;\n    y = y + x;\n    return y;\n}\n";
    const forwarded = "fn copy(x: u32) u32 {\n    var y: u32 = 0;\n    y = x;\n    return y;\n}\n";

    try expect_count(.zig, plain, 1);
    try expect_count(.zig, branched, 1);
    try expect_count(.zig, braceless, 1);
    try expect_count(.rust, rust, 1);
    try testing.expect_quiet(@This(), .zig, forwarded);
}

test "arithmetic in a parenthesised condition, switch subject, or ternary test is quiet" {
    const zig_paren = "fn f(flags: u32, a: u32, b: u32) u32 {\n" ++
        "    return if ((flags & 4) != 0) a else b;\n}\n";

    const zig_call = "fn f(x: u32) ?u32 {\n    return if (count(x + 1) == 2) 3 else null;\n}\n";

    const zig_switch = "fn f(x: u32) u32 {\n" ++
        "    return switch (x % 4) { 0 => 4, 1 => 8, else => 16 };\n}\n";

    const zig_bound = "fn f(x: u32) u32 {\n" ++
        "    const picked = switch (x % 4) { 0 => 4, else => 8 };\n    return picked;\n}\n";

    const py_modulo = "def f(a, b, x):\n    return a if x % 2 else b\n";
    const py_paren = "def f(a, b, x):\n    return a if (x + 1) > 2 else b\n";
    const py_cast = "def f(a, b, x):\n    return a if int(x + 1) == 2 else b\n";

    const zig_prong = "fn f(x: u32, a: u32) u32 {\n" ++
        "    return switch (x % 4) { 0 => a + 1, else => 0 };\n}\n";

    const zig_then = "fn f(flags: u32, a: u32, b: u32) u32 {\n" ++
        "    return if ((flags & 4) != 0) a + 1 else b;\n}\n";

    const py_then = "def f(flag, x, y):\n    return x + 1 if flag else y\n";
    const py_else = "def f(flag, a, x):\n    return a if flag else x + 1\n";

    try testing.expect_quiet(@This(), .zig, zig_paren);
    try testing.expect_quiet(@This(), .zig, zig_call);
    try testing.expect_quiet(@This(), .zig, zig_switch);
    try testing.expect_quiet(@This(), .zig, zig_bound);
    try testing.expect_quiet(@This(), .python, py_modulo);
    try testing.expect_quiet(@This(), .python, py_paren);
    try testing.expect_quiet(@This(), .python, py_cast);
    try expect_count(.zig, zig_prong, 1);
    try expect_count(.zig, zig_then, 1);
    try expect_count(.python, py_then, 1);
    try expect_count(.python, py_else, 1);
}

test "a zig struct named like a python numeric type and a zig composite literal are quiet" {
    const decimal = "fn f(x: u32) Decimal {\n" ++
        "    return .{ .exponent = x + 1, .mantissa = 1 };\n}\n";

    const complex = "fn f(x: u32) Complex {\n    return Complex{ .re = x + 1, .im = 0 };\n}\n";
    const called = "fn f(biased: i32) Decimal {\n    return scaled(biased - 1075);\n}\n";
    const number = "fn f(x: u32) Number {\n    return .{ .value = x * 2 };\n}\n";
    const labeled = "fn f(x: u32) u32 {\n    return blk: { break :blk x + 1; };\n}\n";
    const py_decimal = "def f(x: Decimal) -> Decimal:\n    return x * 2\n";

    try testing.expect_quiet(@This(), .zig, decimal);
    try testing.expect_quiet(@This(), .zig, complex);
    try testing.expect_quiet(@This(), .zig, called);
    try testing.expect_quiet(@This(), .zig, number);
    try expect_count(.zig, labeled, 1);
    try expect_count(.python, py_decimal, 1);
}

test "a cast or literal step of an asserted field path restates its bound" {
    const slice_length = "fn size(text: []const u8) u32 {\n" ++
        "    assert(text.len <= std.math.maxInt(u32));\n    work();\n" ++
        "    return @intCast(text.len);\n}\n";

    const stepped = "fn next(queue: Queue) u32 {\n    assert(queue.count < 10);\n" ++
        "    work();\n    return queue.count + 1;\n}\n";

    const nested = "fn last(self: Self) u32 {\n    assert(self.items.len > 0);\n" ++
        "    work();\n    return @intCast(self.items.len - 1);\n}\n";

    const unchecked = "fn size(text: []const u8) u32 {\n    return @intCast(text.len);\n}\n";

    const wrong_owner = "fn next(queue: Queue, other: Queue) u32 {\n" ++
        "    assert(other.count < 10);\n    work();\n    return queue.count + 1;\n}\n";

    const dynamic = "fn next(queue: Queue, step: u32) u32 {\n    assert(queue.count < 10);\n" ++
        "    work();\n    return queue.count + step;\n}\n";

    const doubled = "fn next(queue: Queue) u32 {\n    assert(queue.count < 10);\n" ++
        "    work();\n    return queue.count * 2;\n}\n";

    try testing.expect_quiet(@This(), .zig, slice_length);
    try testing.expect_quiet(@This(), .zig, stepped);
    try testing.expect_quiet(@This(), .zig, nested);
    try expect_count(.zig, unchecked, 1);
    try expect_count(.zig, wrong_owner, 1);
    try expect_count(.zig, dynamic, 1);
    try expect_count(.zig, doubled, 1);
}

test "a cast of a literal computes no runtime value" {
    const quiet_zig = [_][]const u8{
        "fn f() u32 {\n    return @as(u32, 0);\n}\n",
        "fn f() ?u32 {\n    return @as(?u32, null);\n}\n",
        "fn f() u32 {\n    return @intCast(5);\n}\n",
        "fn f() f64 {\n    return @bitCast(@as(u64, 0x7ff8000000000000));\n}\n",
        "const Count = u32;\nfn f() Count {\n    return @as(Count, 0);\n}\n",
    };

    for (quiet_zig) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    try testing.expect_quiet(@This(), .rust, "fn f() -> u32 {\n    return 0 as u32;\n}\n");
    try testing.expect_quiet(@This(), .zig, "fn f(x: u16) u32 {\n    return @as(u32, x);\n}\n");
    try testing.expect_quiet(
        @This(),
        .zig,
        "fn f(x: u64) f64 {\n    return @bitCast(@as(u64, x));\n}\n",
    );
    try expect_count(.zig, "fn f(x: u64) u32 {\n    return @intCast(x);\n}\n", 1);
    try expect_count(.rust, "fn f(x: u16) -> u32 {\n    return x as u32;\n}\n", 1);
}

test "a zig method, field, or enum literal sharing a cast builtin name is not a cast" {
    const method = "fn f(file: File, n: u32) u32 {\n    return file.truncate(n);\n}\n";
    const enum_lit = "fn f() u32 {\n    return pick(.truncate);\n}\n";
    const field = "fn f(held: Holder) u32 {\n    return held.as;\n}\n";
    const ts_field = "function read(held: Holder): number {\n    return held.as;\n}\n";
    const builtin = "fn f(n: u32) u8 {\n    return @truncate(n);\n}\n";

    try testing.expect_quiet(@This(), .zig, method);
    try testing.expect_quiet(@This(), .zig, enum_lit);
    try testing.expect_quiet(@This(), .zig, field);
    try testing.expect_quiet(@This(), .typescript, ts_field);
    try expect_count(.zig, builtin, 1);
}

test "a numeric value whose name starts with err is not an error return" {
    const sum = "fn f(errors: u32, warnings: u32) u32 {\n    return errors + warnings;\n}\n";
    const scaled = "fn f(error_count: u32) u32 {\n    return error_count * 2;\n}\n";

    const incremented = "fn f(x: u32) u32 {\n    var errors: u32 = x;\n" ++
        "    errors += 1;\n    return errors;\n}\n";

    const bare_error = "fn f(x: u32) u32 {\n    var err: u32 = x;\n" ++
        "    err += 1;\n    return err;\n}\n";

    const python = "def f(errors: int, warnings: int) -> int:\n    return errors + warnings\n";

    const zig_error = "fn f(x: u32) !u32 {\n    if (x == 0) return error.Empty;\n" ++
        "    return x;\n}\n";

    const rust_error = "fn f(x: u32) -> Result<u32, u32> {\n" ++
        "    if x == 0 { return Err(x + 1); }\n    return Ok(x);\n}\n";

    try expect_count(.zig, sum, 1);
    try expect_count(.zig, scaled, 1);
    try expect_count(.zig, incremented, 1);
    try expect_count(.zig, bare_error, 1);
    try expect_count(.python, python, 1);
    try testing.expect_quiet(@This(), .zig, zig_error);
    try testing.expect_quiet(@This(), .rust, rust_error);
}

test "python typing wrappers, unions, annotations, quotes, and type aliases are numeric" {
    const numeric = [_][]const u8{
        "def f(x: int) -> typing.Optional[int]:\n    return x * 2\n",
        "def f(x: int) -> Union[int, None]:\n    return x * 2\n",
        "def f(x: float) -> typing.Union[None, float]:\n    return x * 2\n",
        "def f(x: int) -> None | int:\n    return x * 2\n",
        "def f(x: int) -> Annotated[int, \"cents\"]:\n    return x * 2\n",
        "def f(x: int) -> \"int\":\n    return x * 2\n",
        "def f(x) -> \"Decimal\":\n    return x * 2\n",
        "type Count = int\n\n\ndef f(x: int) -> Count:\n    return x * 2\n",
    };

    for (numeric) |source| {
        try expect_count(.python, source, 1);
    }

    const non_numeric = [_][]const u8{
        "def f(x: int) -> Union[int, str]:\n    return x * 2\n",
        "def f(x: int) -> int | str:\n    return x * 2\n",
        "def f(x) -> Annotated[str, \"name\"]:\n    return x * 2\n",
        "def f(x) -> \"str\":\n    return x * 2\n",
        "type Label = str\n\n\ndef f(x) -> Label:\n    return x * 2\n",
    };

    for (non_numeric) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "arithmetic on a chained index or indexed call result computes the value" {
    const matrix = "fn f(m: [2][2]u32) u32 {\n    return m[0][1] * 2;\n}\n";
    const sliced = "fn f(v: Vec) u32 {\n    return v.slice()[0] * 2;\n}\n";
    const python = "def f(data) -> int:\n    return data[\"a\"][\"b\"] * 2\n";
    const bare_zig = "fn f(m: [2][2]u32) u32 {\n    return m[0][1];\n}\n";
    const bare_py = "def f(data) -> int:\n    return data[\"a\"][\"b\"]\n";

    try expect_count(.zig, matrix, 1);
    try expect_count(.zig, sliced, 1);
    try expect_count(.python, python, 1);
    try testing.expect_quiet(@This(), .zig, bare_zig);
    try testing.expect_quiet(@This(), .python, bare_py);
}

test "a field, enum literal, or string in an assertion does not assert a local" {
    const field = "fn f(queue: Queue, x: u32) u32 {\n" ++
        "    assert(queue.count <= queue.capacity);\n" ++
        "    const count = x + 1;\n    return count;\n}\n";

    const enum_lit = "fn f(kind: Kind, x: u32) u32 {\n    assert(kind != .total);\n" ++
        "    const total = x + 1;\n    return total;\n}\n";

    const string_lit = "fn f(name: []const u8, x: u32) u32 {\n" ++
        "    assert(std.mem.eql(u8, \"total\", name));\n" ++
        "    const total = x + 1;\n    return total;\n}\n";

    const py_field = "def f(obj, x):\n    assert obj.total > 0\n    total = x + 1\n" ++
        "    log(total)\n    return total\n";

    const checked = "fn f(queue: Queue, x: u32) u32 {\n    const count = x + 1;\n" ++
        "    assert(count <= queue.capacity);\n    log(count);\n    return count;\n}\n";

    try expect_count(.zig, field, 1);
    try expect_count(.zig, enum_lit, 1);
    try expect_count(.zig, string_lit, 1);
    try expect_count(.python, py_field, 1);
    try testing.expect_quiet(@This(), .zig, checked);
}

test "sibling scopes and unconditional rebindings do not pollute a returned variable" {
    const zig_if = "fn f(x: u32, cond: bool) u32 {\n    if (cond) {\n" ++
        "        const y = x * 2;\n        use(y);\n    }\n" ++
        "    const y = g(x);\n    return y;\n}\n";

    const zig_for = "fn f(xs: []const u32, x: u32) u32 {\n    for (xs) |v| {\n" ++
        "        const y = v * 2;\n        use(y);\n    }\n" ++
        "    const y = g(x);\n    return y;\n}\n";

    const zig_aug = "fn f(x: u32, cond: bool) u32 {\n    if (cond) {\n" ++
        "        var y: u32 = 0;\n        y += x;\n        use(y);\n    }\n" ++
        "    const y = g(x);\n    return y;\n}\n";

    const py_rebind = "def f(x):\n    y = x * 2\n    y = g(y)\n    return y\n";

    const py_conditional = "def f(x, cond):\n    y = x * 2\n    if cond:\n" ++
        "        y = g(y)\n    return y\n";

    const zig_outer = "fn f(x: u32, cond: bool) u32 {\n    var y: u32 = 0;\n" ++
        "    if (cond) {\n        y += x;\n    }\n    return y;\n}\n";

    const go_copy = "package main\n\nfunc f(n int) int {\n\tx := n * 2\n\ta := x\n" ++
        "\t_ = a\n\treturn x\n}\n";

    try testing.expect_quiet(@This(), .zig, zig_if);
    try testing.expect_quiet(@This(), .zig, zig_for);
    try testing.expect_quiet(@This(), .zig, zig_aug);
    try testing.expect_quiet(@This(), .python, py_rebind);
    try expect_count(.python, py_conditional, 1);
    try expect_count(.zig, zig_outer, 1);
    try expect_count(.go, go_copy, 1);
}

test "unpacking tracks each target slot and zig overflow builtins compute their result" {
    const py_second = "def f(x):\n    a, b = x * 2, x\n    return b\n";
    const py_first = "def f(x):\n    a, b = x * 2, x\n    return a\n";
    const py_paren = "def f(x):\n    (a, b) = (x * 2, x)\n    return b\n";

    const zig_first = "fn f(x: u32) u32 {\n    const a, const b = .{ x * 2, x };\n" ++
        "    _ = b;\n    return a;\n}\n";

    const zig_second = "fn f(x: u32) u32 {\n    const a, const b = .{ x * 2, x };\n" ++
        "    _ = a;\n    return b;\n}\n";

    const zig_overflow = "fn f(x: u32) u32 {\n" ++
        "    const product, const overflow = @mulWithOverflow(x, 2);\n" ++
        "    _ = overflow;\n    return product;\n}\n";

    const zig_const_overflow = "fn f() u32 {\n" ++
        "    const product, const overflow = @mulWithOverflow(3, 2);\n" ++
        "    _ = overflow;\n    return product;\n}\n";

    try testing.expect_quiet(@This(), .python, py_second);
    try expect_count(.python, py_first, 1);
    try testing.expect_quiet(@This(), .python, py_paren);
    try expect_count(.zig, zig_first, 1);
    try testing.expect_quiet(@This(), .zig, zig_second);
    try expect_count(.zig, zig_overflow, 1);
    try testing.expect_quiet(@This(), .zig, zig_const_overflow);
}

test "a forwarded call whose argument computes is quiet while cast calls still report" {
    const quiet_sources = [_]struct { Language, []const u8 }{
        .{ .zig, "fn f(x: u32) u32 {\n    return g(x + 1);\n}\n" },
        .{
            .zig,
            "fn f(child: Child, source_color: u32, level: u32) !u32 {\n" ++
                "    return try child.getPaletteIndex(source_color, level + 1);\n}\n",
        },
        .{ .zig, "fn f(x: u32) u32 {\n    const y = g(x + 1);\n    return y;\n}\n" },
        .{ .zig, "fn f(b: []const u8) u32 {\n    return foo(\"a\" ++ b);\n}\n" },
        .{
            .python,
            "def view(request, number):\n" ++
                "    return render(request, \"a.html\", {\"next\": number + 1})\n",
        },
        .{ .python, "def view(name):\n    return HttpResponse(\"hello %s\" % name)\n" },
        .{
            .python,
            "def totals(self):\n    return self.annotate(total=F(\"price\") * F(\"count\"))\n",
        },
        .{ .rust, "fn index(table: &Table, at: usize) -> usize {\n    table.find(at + 1)\n}\n" },
        .{ .rust, "fn load(held: u32) -> usize {\n    unsafe { store(held as usize) }\n}\n" },
    };

    for (quiet_sources) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }

    const py_int = "def f(x) -> int:\n    return int(x + 1)\n";

    const zig_lossy_sum = "fn f(sec: i64, nsec: i64) i64 {\n" ++
        "    return std.math.lossyCast(i64, sec +| nsec);\n}\n";

    const zig_lossy = "fn f(sec: i64) i32 {\n    return std.math.lossyCast(i32, sec);\n}\n";
    const zig_outside = "fn f(x: u32) u32 {\n    return g(x + 1) + 1;\n}\n";

    try expect_count(.python, py_int, 1);
    try expect_count(.zig, zig_lossy_sum, 1);
    try expect_count(.zig, zig_lossy, 1);
    try expect_count(.zig, zig_outside, 1);
}

test "python string formatting, concatenation, f-strings, and generators are not arithmetic" {
    const quiet_sources = [_][]const u8{
        "def f(a, b):\n    return \"%s/%s\" % (a, b)\n",
        "def f(a):\n    return \"%d\" % (a + 1)\n",
        "def f(name):\n    return \"a\" + name\n",
        "def f(name):\n    return name + \"a\"\n",
        "def f(first, last):\n    return \"a\" + first + last\n",
        "def f(x):\n    return f\"{x * 2}\"\n",
        "def f(x, name):\n    return f\"{x * 2}\" + name\n",
        "def f(xs):\n    return (x * 2 for x in xs)\n",
    };

    for (quiet_sources) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    try expect_count(.python, "def f(a, b):\n    return a % b\n", 1);
    try expect_count(.python, "def f(a, b):\n    return a + b\n", 1);
    try expect_count(.python, "def f(x):\n    return len(\"abc\") + x\n", 1);
}

test "a cast of a rust tuple field is a runtime value, while a literal cast is quiet" {
    const tuple_cast =
        "impl Id {\n    pub fn as_i32(self) -> i32 {\n        self.0 as i32\n    }\n}\n";

    const nested_cast =
        "impl Pair {\n    pub fn as_i32(self) -> i32 {\n        self.0.1 as i32\n    }\n}\n";

    const literal_cast = "fn zero() -> i32 {\n    0 as i32\n}\n";

    try expect_count(.rust, tuple_cast, 1);
    try expect_count(.rust, nested_cast, 1);
    try testing.expect_quiet(@This(), .rust, literal_cast);
}

test "python bare math builtins are transparent while methods and ordinary calls stay quiet" {
    const reported = [_][]const u8{
        "def f(a, b):\n    return max(a + b, 0)\n",
        "def f(a, b):\n    return round(a / b, 2)\n",
        "def f(a, b):\n    return min(a + b, 9)\n",
        "def f(a, b):\n    return abs(a - b)\n",
        "def f(rows):\n    return sum(row * 2 for row in rows)\n",
        "def f(a, b):\n    return pow(a + 1, b)\n",
        "def f(a, b):\n    total = max(a + b, 0)\n    return total\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    const quiet = [_][]const u8{
        "def f(x):\n    return g(x + 1)\n",
        "def f(obj, a, b):\n    return obj.max(a + b, 0)\n",
        "def f(a, b):\n    return max(a, b)\n",
        "def f(a, b):\n    total = max(a + b, 0)\n    assert total >= 0\n    return total\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a comment inside a multiline python return expression never changes the verdict" {
    const quiet = [_][]const u8{
        "def f(count):\n    return (\n        \"a\"  # prefix\n        + str(count)\n    )\n",
        "def f(count):\n    return (\n        # leading\n        \"a\"\n        # mid\n" ++
            "        +  # op\n        str(count)  # trailing\n    )\n",
        "def f(count):\n    return (\n        str(count)\n        +  # op\n        \"a\"\n" ++
            "    )\n",
        "def f(a):\n    return (\n        \"%d\"  # fmt\n        % (a + 1)\n    )\n",
        "def f(count):\n    return (\n        # note\n        [count * 2]\n    )\n",
        "def f(xs, i):\n    return (\n        xs  # list\n        [i + 1]\n    )\n",
        "def f(x):\n    return (\n        g  # callee\n        (x + 1)\n    )\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    const reported = [_][]const u8{
        "def f(a, b):\n    return (\n        a  # first\n        +  # op\n        b\n    )\n",
        "def f(a, b):\n    return (\n        a  # first\n        *  # op\n        b\n    )\n",
        "def f(a, b):\n    return (\n        a  # first\n        &  # op\n        b\n    )\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }
}

test "python math and numeric types resolve across direct and renamed imports" {
    const reported = [_][]const u8{
        "from math import ceil\n\n\ndef f(a, b):\n    return ceil(a / b)\n",
        "from math import ceil as c\n\n\ndef f(a, b):\n    return c(a / b)\n",
        "import math as m\n\n\ndef f(a, b):\n    return m.ceil(a / b)\n",
        "from math import floor, trunc\n\n\ndef f(a, b):\n    return floor(a / b)\n",
        "from math import trunc as tr\n\n\ndef f(a, b):\n    return tr(a / b)\n",
        "from decimal import Decimal as Dec\n\n\ndef f(a, b) -> Dec:\n    return a * b\n",
        "from decimal import Decimal as Dec\n\n\ndef f(a, b) -> \"Dec\":\n    return a * b\n",
        "from decimal import Decimal as Dec\n\n\ndef f(a, b) -> Dec | None:\n    return a * b\n",
        "from decimal import Decimal as Dec\nfrom typing import Optional as Opt\n\n\n" ++
            "def f(a, b) -> Opt[Dec]:\n    return a * b\n",
        "import typing as t\nfrom decimal import Decimal as Dec\n\n\n" ++
            "def f(a, b) -> t.Optional[Dec]:\n    return a * b\n",
        "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
            "    from decimal import Decimal as Dec\n\n\n" ++
            "def f(a, b) -> \"Dec\":\n    return a * b\n",
        "import decimal as d\n\n\ndef f(a, b) -> d.Decimal:\n    return a * b\n",
        "from decimal import Decimal as Dec\n\n\ndef f(a, b):\n    return Dec(a + b)\n",
        "import decimal as d\n\n\ndef f(a, b):\n    return d.Decimal(a + b)\n",
        "from fractions import Fraction as Frac\n\n\ndef f(a, b) -> Frac:\n    return a / b\n",
        "from fractions import Fraction as Frac\n\n\ndef f(a, b):\n    return Frac(a + b, b)\n",
        "from builtins import round as r\n\n\ndef f(a, b):\n    return r(a / b, 2)\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    const quiet = [_][]const u8{
        "from math import ceil\n\n\ndef f(x):\n    return ceil(x)\n",
        "from mymod import ceil\n\n\ndef f(a, b):\n    return ceil(a / b)\n",
        "import mymod as m\n\n\ndef f(a, b):\n    return m.ceil(a / b)\n",
        "from mymod import Decimal as Dec\n\n\ndef f(a, b) -> Dec:\n    return a * b\n",
        "from mymod import Decimal as Dec\n\n\ndef f(a, b):\n    return Dec(a + b)\n",
        "from decimal import Decimal as Dec\n\n\ndef f(x) -> Dec:\n    return Dec(x)\n",
        "from decimal import Decimal as Dec\n\n\ndef f(a, b) -> Dec:\n    total = a * b\n" ++
            "    assert total >= 0\n    return total\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "zig @intFromBool and std.math.cast cannot fail and stay quiet" {
    const quiet = [_][]const u8{
        "fn bit(flag: bool) u1 {\n    return @intFromBool(flag);\n}\n",
        "fn less(left: u32, right: u32) u1 {\n    assert(left < 10);\n" ++
            "    assert(right < 10);\n    return @intFromBool(left < right);\n}\n",
        "fn cmp(left: u32, right: u32) u1 {\n    return @intFromBool(left < right);\n}\n",
        "fn bound(left: u32, right: u32) u1 {\n    const bit = @intFromBool(left < right);\n" ++
            "    return bit;\n}\n",
        "fn widened(flag: bool) usize {\n    return @as(usize, @intFromBool(flag));\n}\n",
        "fn narrow(left: u32) ?u8 {\n    return std.math.cast(u8, left);\n}\n",
        "fn short_cast(left: u32) ?u8 {\n    return math.cast(u8, left);\n}\n",
        "fn local_cast(left: u32) ?u8 {\n    const out = std.math.cast(u8, left);\n" ++
            "    return out;\n}\n",
        "fn clamped(seconds: i64) u64 {\n" ++
            "    return std.math.cast(u64, seconds) orelse std.math.maxInt(u64);\n}\n",
        "fn parsed(raw: i64) !u32 {\n" ++
            "    return std.math.cast(u32, raw) orelse error.Malformed;\n}\n",
        "fn checked_int_cast(left: u32) u8 {\n    assert(left <= std.math.maxInt(u8));\n" ++
            "    work();\n    return @intCast(left);\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    const reported = [_][]const u8{
        "fn add_bit(base: u32, flag: bool) u32 {\n    return base + @intFromBool(flag);\n}\n",
        "fn add_widened(flag: bool) u32 {\n    return @as(u32, @intFromBool(flag)) + 1;\n}\n",
        "fn cast_sum(left: u32, right: u32) ?u8 {\n" ++
            "    return std.math.cast(u8, left + right);\n}\n",
        "fn lossy(left: u32) u8 {\n    return std.math.lossyCast(u8, left);\n}\n",
        "fn unchecked_int_cast(left: u32) u8 {\n    return @intCast(left);\n}\n",
    };

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "zig @backingInt on a closed enum is quiet while non-exhaustive enums report" {
    const quiet = [_][]const u8{
        "pub const Kind = enum(u16) {\n    a,\n    b,\n\n" ++
            "    pub fn to_u16(kind: Kind) u16 {\n        return @backingInt(kind);\n    }\n};\n",
        "const Kind = enum(u8) {\n    a,\n    b,\n\n" ++
            "    fn code(self: @This()) u8 {\n        return @backingInt(self);\n    }\n};\n",
        "const Kind = enum(u8) { a, b };\n\nfn tag(kind: Kind) u8 {\n" ++
            "    return @" ++ "intFromEnum(kind);\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn tag(kind: Kind) u8 {\n" ++
            "    const n = @backingInt(kind);\n    return n;\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn tag(kind: Kind) u32 {\n" ++
            "    return @as(u32, @backingInt(kind));\n}\n",
        "const Kind = enum(u8) { a, b };\nconst Token = struct { kind: Kind };\n\n" ++
            "fn tag(token: *const Token) u8 {\n    return @backingInt(token.kind);\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn deref(kind: *const Kind) u8 {\n" ++
            "    return @backingInt(kind.*);\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn unwrap(kind: ?Kind) u8 {\n" ++
            "    return @backingInt(kind.?);\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn local(kind: Kind) u8 {\n" ++
            "    const copy = kind;\n    return @backingInt(copy);\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn kind_of(x: u32) Kind {\n" ++
            "    return if (x == 0) .a else .b;\n}\n\n" ++
            "fn tag(x: u32) u8 {\n    return @backingInt(kind_of(x));\n}\n",
        "const Flags = packed struct(u2) { a: bool, b: bool };\n\n" ++
            "fn bits(flags: Flags) u2 {\n    return @backingInt(flags);\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    const reported = [_][]const u8{
        "const Open = enum(u8) { a, _ };\n\nfn tag(open: Open) u8 {\n" ++
            "    return @backingInt(open);\n}\n",
        "const FileID = enum(u32) {\n    _,\n\n    fn index(file: FileID) u32 {\n" ++
            "        return @backingInt(file);\n    }\n};\n",
        "const Open = enum(u8) { a, _ };\n\nfn tag(open: Open) u8 {\n" ++
            "    return @" ++ "intFromEnum(open);\n}\n",
        "const Bits = packed struct(u8) { a: bool, b: u7 };\n\n" ++
            "fn bits(held: Bits) u8 {\n    return @backingInt(held);\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn next(kind: Kind) u8 {\n" ++
            "    return @backingInt(kind) + 1;\n}\n",
        "const Kind = enum(u8) { a, b };\n\nfn next(kind: Kind) u32 {\n" ++
            "    return @as(u32, @backingInt(kind)) + 1;\n}\n",
    };

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "zig @backingInt closes through an imported enum and reports an open one" {
    const kinds = "pub const Closed = enum(u8) { off, on };\n" ++
        "pub const Open = enum(u8) { off, _ };\n";

    const main = "const kinds = @import(\"kinds.zig\");\n\n" ++
        "fn closed_code(value: kinds.Closed) u8 {\n    return @backingInt(value);\n}\n\n" ++
        "fn open_code(value: kinds.Open) u8 {\n    return @backingInt(value);\n}\n";

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = "kinds.zig", .data = kinds });
    try temporary.dir.writeFile(io, .{ .sub_path = "main.zig", .data = main });

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "main.zig",
    });

    defer gpa.free(path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const imported: testing.Imported = .{ .imports = &imports, .path = path };
    var findings = try testing.analyze_imported(@This(), main, &imported);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "open_code") != null);
}

test "zig hashes built from wrapping operators, xor, rotations, and hash calls are quiet" {
    const quiet = [_][]const u8{
        "fn mix(left: u64, right: u64) u64 {\n    return left ^ right;\n}\n",
        "fn mix(left: u64, right: u64) u64 {\n    return (left *% 31) ^ right;\n}\n",
        "fn wrap(a: u32) u32 {\n    return a +% 1;\n}\n",
        "fn flip(v: u32) u32 {\n    return v ^ 1;\n}\n",
        "fn neg(a: u32) u32 {\n    return -%a;\n}\n",
        "fn invert(a: u32) u32 {\n    return ~a;\n}\n",
        "fn shiftmix(v: u64) u64 {\n    return v ^ (v >> 47);\n}\n",
        "fn rot(v: u64) u64 {\n    return std.math.rotl(u64, v, 7);\n}\n",
        "fn rotr(v: u64) u64 {\n    return std.math.rotr(u64, v, 7);\n}\n",
        "fn swap(v: u64) u64 {\n    return @byteSwap(v +% 1);\n}\n",
        "fn xorshift(seed: u64) u64 {\n    var state = seed;\n    state ^= state << 13;\n" ++
            "    state ^= state >> 7;\n    state ^= state << 17;\n    return state;\n}\n",
        "const Space = enum(u8) { a, b };\n\n" ++
            "fn name_hash(space: Space, bytes: []const u8) u32 {\n" ++
            "    var hash: u32 = 0x811c9dc5 ^ @as(u32, @backingInt(space));\n" ++
            "    for (bytes) |byte| hash = (hash ^ byte) *% 0x01000193;\n    return hash;\n}\n",
        "fn indexes_hash(indexes: []const u32) u64 {\n" ++
            "    var hash: u64 = 1469598103934665603;\n" ++
            "    for (indexes) |index| hash = (hash ^ index) *% 1099511628211;\n" ++
            "    return hash;\n}\n",
        "fn split_mix(seed: u64) u64 {\n    var value = seed;\n" ++
            "    value = (value ^ (value >> 30)) *% 0xbf58_476d_1ce4_e5b9;\n" ++
            "    value ^= value >> 31;\n    return value;\n}\n",
        "fn mix_of(key: u64) u64 {\n    var hash = key;\n    hash ^= hash >> 33;\n" ++
            "    hash *%= 0xff51_afd7_ed55_8ccd;\n    hash ^= hash >> 33;\n    return hash;\n}\n",
        "fn step(seed: u64, x: u64) u64 {\n    var hash = seed;\n    hash +%= x;\n" ++
            "    hash = std.math.rotl(u64, hash, 7);\n    return hash;\n}\n",
        "fn widen(bytes: []const u8) u64 {\n    var hash: u64 = 0;\n" ++
            "    for (bytes) |byte| hash = (hash ^ @as(u64, byte)) *% 31;\n    return hash;\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }
}

test "zig @truncate of a hash call or wrapping value is quiet while checked math reports" {
    const quiet = [_][]const u8{
        "fn hash_bytes(bytes: []const u8) u32 {\n" ++
            "    return @truncate(std.hash.Wyhash.hash(0, bytes));\n}\n",
        "fn final_u32(hasher: *Hasher) u32 {\n" ++
            "    return @as(u32, @truncate(hasher.final()));\n}\n",
        "fn fold_mix(left: u64, right: u64) u32 {\n" ++
            "    return @truncate((left *% 31) ^ right);\n}\n",
        "fn fold_loop(bytes: []const u8) u32 {\n    var hash: u64 = 1469598103934665603;\n" ++
            "    for (bytes) |b| hash = (hash ^ b) *% 1099511628211;\n" ++
            "    return @truncate(hash);\n}\n",
        "fn fold_two(bytes: []const u8) u32 {\n" ++
            "    const hash_u64 = std.hash.Wyhash.hash(0, bytes);\n" ++
            "    return @as(u32, @truncate(hash_u64)) ^ @as(u32, @truncate(hash_u64 >> 32));\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    const reported = [_][]const u8{
        "fn add(a: u64, b: u64) u64 {\n    return a + b;\n}\n",
        "fn mul(a: u64, b: u64) u64 {\n    return a * b;\n}\n",
        "fn sum_all(xs: []const u64) u64 {\n    var sum: u64 = 0;\n" ++
            "    for (xs) |x| sum += x;\n    return sum;\n}\n",
        "fn trunc_add(a: u64, b: u64) u32 {\n    return @truncate(a + b);\n}\n",
        "fn trunc_plain(a: u64) u32 {\n    return @truncate(a);\n}\n",
        "fn checked_then_wrap(a: u64, b: u64) u64 {\n    return (a + b) *% 31;\n}\n",
        "fn checked_local_then_wrap(a: u64, b: u64, byte: u8) u64 {\n" ++
            "    var hash = a + b;\n    hash = (hash ^ byte) *% 31;\n    return hash;\n}\n",
        "fn checked_local_trunc(a: u64, b: u64, byte: u8) u32 {\n" ++
            "    var hash = a + b;\n    hash = (hash ^ byte) *% 31;\n" ++
            "    return @truncate(hash);\n}\n",
        "fn checked_xor_rhs(seed: u64, a: u64, b: u64) u64 {\n" ++
            "    var hash = seed;\n    hash ^= a + b;\n    return hash;\n}\n",
        "fn checked_rotl(a: u64, b: u64) u64 {\n" ++
            "    return std.math.rotl(u64, a + b, 7);\n}\n",
        "fn masked_wrap(a: u64, b: u64, mask: u64) u64 {\n" ++
            "    return (a -% b) & mask;\n}\n",
        "fn mod_wrap(a: u64) u64 {\n    return (a *% 31) % 100;\n}\n",
        "fn overwritten_hash(bytes: []const u8, plain: u64) u32 {\n" ++
            "    var hash = std.hash.Wyhash.hash(0, bytes);\n    hash = plain;\n" ++
            "    return @truncate(hash);\n}\n",
    };

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "zig enum backing cast with a long argument expression does not overflow path parsing" {
    const source =
        "const Mode = enum(u8) { a, b };\n" ++
        "fn code(a: u8, b: u8, c: u8, d: u8, e: u8) u8 {\n" ++
        "    return @" ++ "intFromEnum(\n" ++
        "        if (a == 0 and b == 0 and c == 0 and d == 0 and e == 0) Mode.a else Mode.b,\n" ++
        "    );\n" ++
        "}\n";

    try expect_count(.zig, source, 1);
}

test {
    _ = assert_return_value_checks;
    _ = assert_return_value_javascript;
    _ = assert_return_value_languages;
    _ = @import("assert_return_value_model_test.zig");
    _ = @import("assert_return_value_test.zig");
}

test "TIGER-345 a starred or nested unpacking target reads its own slot" {
    const before = "def f(x, rows):\n    ";

    for ([_]struct { []const u8, []const u8, u32 }{
        .{ "*rest, b = x, x, x * 2", "b", 1 },
        .{ "*rest, b = x * 2, x * 2, x", "b", 0 },
        .{ "*rest, a, b = x, x, x * 2, x", "a", 1 },
        .{ "*rest, a, b = x, x, x * 2, x", "b", 0 },
        .{ "[*rest, b] = [x, x * 2]", "b", 1 },
        .{ "a, *rest = x * 2, x, x", "a", 1 },
        .{ "a, *rest = x * 2, x, x", "rest", 0 },
        .{ "(a, b), c = (x * 2, x), x", "a", 1 },
        .{ "(a, b), c = (x * 2, x), x", "b", 0 },
        .{ "(a, b), c = (x * 2, x), x", "c", 0 },
        .{ "a, (b, c) = x, (x, x * 2)", "c", 1 },
        .{ "a, (b, [c, *d]) = x, (x, [x, x * 2])", "c", 0 },
        .{ "(rows[b], a), b = (x * 2, x), x", "b", 0 },
        .{ "(a, b), c = (*rows, x), x * 2", "c", 1 },
        .{ "a, b = rows", "a", 0 },
    }) |row| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.print(
            "{s}{s}\n    return {s}\n",
            .{ before, row[0], row[1] },
        );

        const source = writer.buffered();
        var findings = try testing.analyze(@This(), .python, source);
        defer findings.deinit();

        try std.testing.expectEqual(row[2], findings.count());
    }
}

test "TIGER-1904 a private python name written once returns the value that is checked" {
    const once =
        \\class A:
        \\    def run(self, count: int) -> int:
        \\        assert count < 10
        \\        __following = count + 1
        \\        return __following
        \\
    ;

    const twice =
        \\class A:
        \\    def run(self, count: int) -> int:
        \\        assert count < 10
        \\        __following = count + 1
        \\        __following = count * 3
        \\        return __following
        \\
    ;

    try testing.expect_mangled_alike(@This(), once, 0);
    try testing.expect_mangled_alike(@This(), twice, 1);
}
