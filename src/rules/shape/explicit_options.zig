const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Call = scylla.View.Call;
const Context = @import("../context.zig");
const Function = scylla.View.Function;
const Parameter = scylla.View.Parameter;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const ZigView = scylla.zig.View;

const Filled = enum {
    options,
    unfit,
    value,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Explicitly pass options to library functions at the call site, instead " ++
                "of relying on the defaults. For example, write " ++
                "`@prefetch(a, .{ .cache = .data, .rw = .read, .locality = 3 });` over " ++
                "`@prefetch(a, .{});`. This improves readability but most of all avoids latent, " ++
                "potentially catastrophic bugs in case the library ever changes its defaults.\"",
        },
    },
    .code = "TS053",
    .default_on = false,
    .description = "A call spells the options it passes, so a change to the callee's defaults " ++
        "cannot change what the call does.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "explicit-options",
    .severity = .information,
    .summary = "Pass options explicitly rather than relying on the callee's defaults",
    .url = "",
};

const alias_step_max: u32 = 16;
const any_type = "anytype";
const argument_spread = "*";
const argument_tuple_type = "ArgsTuple";
const default_type_names = [_][]const u8{ "Default", "Self" };
const default_word = "default";
const dot_braces = ".{}";
const empty_braces = "{}";
const format_count_names = [_][]const u8{ "count", "size" };
const format_markers = [_][]const u8{ "fmt", "format", "print" };

const format_names = [_][]const u8{
    "debug",
    "err",
    "error",
    "fail",
    "fatal",
    "info",
    "log",
    "notice",
    "panic",
    "panicExtra",
    "warn",
    "warning",
};

const import_builtin = "@import";
const log_scope_name = "scoped";
const keyword_spread = "**";
const list_opener = "[";

const option_parameter_suffixes = [_][]const u8{
    "config",
    "flags",
    "kw",
    "kwargs",
    "kwds",
    "options",
    "opts",
    "settings",
};

const option_path_bytes = ".:&*";
const option_path_segments_max: u32 = 4;

const option_type_suffixes = [_][]const u8{
    "Args",
    "Config",
    "Flags",
    "Options",
    "Opts",
    "Params",
    "Settings",
};

const path_separator = ".";

const sentinel_format_names = [_][]const u8{
    "allocPrintSentinel",
    "bufPrintSentinel",
    "printSentinel",
};

const text_walk_max: u32 = 16;
const update_marker = "..";
const zig_equal_word = "eql";
const zig_pointer_qualifiers = [_][]const u8{ "allowzero", "const", "volatile" };

const zig_value_functions = [_][]const u8{
    "@as",
    "@atomicStore",
    "@memset",
    "appendBounded",
    "appendNTimes",
    "appendNTimesAssumeCapacity",
    "appendNTimesBounded",
    "fetchPut",
    "fetchPutAssumeCapacity",
    "initFill",
    "insertBounded",
    "store",
};

pub fn run(context: *const Context, sink: *Sink) void {
    const suffixes = context.conventions.empty_option_suffixes;
    if (suffixes.len == 0) return;

    assert(context.tokens.len <= std.math.maxInt(u32));

    for (suffixes) |suffix| assert(suffix.len > 0);

    report_empty_option_arguments(context, sink);
    report_default_struct_updates(context, sink);
}

fn report_empty_option_arguments(context: *const Context, sink: *Sink) void {
    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const held = call.as_call() orelse continue;

        assert(call.category() == .call);
        assert(call.span().end() <= context.source.len);

        report_call(context, sink, held);
    }
}

fn report_call(context: *const Context, sink: *Sink, call: Call) void {
    assert(call.view.span().end() <= context.source.len);

    if (takes_a_context(context, call)) return;
    if (compares_values(context, call)) return;

    const count = arguments_count(call);
    var arguments = call.arguments();
    var previous: ?View = null;

    assert(count <= call.view.node_count());

    for (0..count) |index| {
        const argument = arguments.next() orelse break;

        assert(argument.index() > call.view.index());

        if (leaves_options_out(
            context,
            call,
            argument,
            .{ .count = count, .index = @intCast(index) },
            previous,
        )) {
            sink.report(
                argument.span(),
                "the argument is an empty literal; pass the options explicitly rather than " ++
                    "relying on the callee's defaults",
            );
        }

        previous = argument;
    }
}

fn leaves_options_out(
    context: *const Context,
    call: Call,
    argument: View,
    options: struct { count: u32, index: u32 },
    previous: ?View,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(options.index < options.count);
    if (previous) |prior| assert(prior.span().end() <= context.source.len);
    assert(argument.index() > call.view.index());

    const target = if (argument == .javascript) script_unwrap_expression(argument) else argument;
    const span = target.span();
    const last = options.index + 1 == options.count;
    if (!names_empty_options(context, target, options.count, last)) return false;
    if (takes_a_value(context, call, options.index)) return false;
    if (builds_an_instance(context, call)) return false;
    if (completes_a_pair(context, target, previous)) return false;

    return switch (filled(context, call, .{ .count = options.count, .index = options.index })) {
        .options => true,
        .unfit => !exempt_unfit(
            context,
            call,
            span,
            .{ .count = options.count, .index = options.index },
            previous,
        ),
        .value => false,
    };
}

fn script_unwrap_expression(expression: View) View {
    assert(expression == .javascript);
    assert(expression.index() < expression.node_count());

    var current = expression;

    for (0..alias_step_max) |_| {
        const inner: ?View = switch (current.javascript.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.child_first(),
            .type_assertion => if (current.javascript.child_at(1)) |child|
                .{ .javascript = child }
            else
                null,
            else => return current,
        };

        current = inner orelse return current;
    }

    return current;
}

fn exempt_unfit(
    context: *const Context,
    call: Call,
    span: Span,
    options: struct { count: u32, index: u32 },
    previous: ?View,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(options.index < options.count);
    if (previous) |prior| assert(prior.span().end() <= context.source.len);

    if (sibling_call_passes_tuple(context, call, span, .{
        .count = options.count,
        .index = options.index,
    })) return true;

    if (passes_format_arguments(
        context,
        call,
        span,
        .{ .count = options.count, .index = options.index },
        previous,
    )) return true;

    if (options.index + 1 != options.count) return false;
    return forwards_its_arguments(context, call, previous);
}

fn sibling_call_passes_tuple(
    context: *const Context,
    call: Call,
    span: Span,
    options: struct { count: u32, index: u32 },
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(options.index < options.count);

    if (context.front.language != .zig) return false;
    if (!is_bare_dot_braces(context, span)) return false;

    const callee = zig_call_callee(call) orelse return false;
    const named = call.name_token() orelse return false;
    const name = context.front_text(named);
    const qualified = is_qualified_zig_callee(callee);
    var calls = context.listed(&.{ .name = name, .role = .tuple_call });

    for (0..calls.remaining()) |_| {
        const node = context.view(calls.next() orelse break);
        if (node.index() == call.view.index()) continue;

        const other = node.as_call() orelse continue;
        const other_named = other.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(other_named), name)) continue;

        const other_callee = zig_call_callee(other) orelse continue;
        if (is_qualified_zig_callee(other_callee) != qualified) continue;
        if (!zig_same_callee(context, &.{ .left = callee, .right = other_callee })) continue;

        const argument = argument_at(other, .{
            .count = options.count,
            .wanted = options.index,
        }) orelse continue;

        if (zig_argument_is_tuple(argument)) return true;
    }

    return false;
}

fn zig_same_callee(
    context: *const Context,
    pair: *const struct { left: ZigView, right: ZigView },
) bool {
    assert(pair.left.index() < pair.left.tree.count());
    assert(pair.right.index() < pair.right.tree.count());

    if (shape.spelled_alike(context, .{ .left = pair.left.span(), .right = pair.right.span() })) {
        return true;
    }

    if (pair.left.kind() != .field_access) return false;
    if (pair.right.kind() != .field_access) return false;

    const left_base = pair.left.child_first() orelse return false;
    const right_base = pair.right.child_first() orelse return false;
    const left_type = zig_receiver_type_span(context, left_base) orelse return false;
    const right_type = zig_receiver_type_span(context, right_base) orelse return false;

    return shape.spelled_alike(context, .{ .left = left_type, .right = right_type });
}

fn zig_receiver_type_span(context: *const Context, receiver: ZigView) ?Span {
    assert(receiver.index() < receiver.tree.count());
    assert(context.front.language == .zig);

    if (receiver.kind() != .identifier_node) return null;

    const bound_index = shape.binding_of(context, receiver.span()) orelse return null;
    const binding = context.front.bindings().at(bound_index);
    const raw_span = zig_binding_type_span(context, &binding) orelse return null;

    return zig_base_type_span(context, raw_span);
}

fn zig_binding_type_span(
    context: *const Context,
    binding: *const scylla.Front.Bindings.Binding,
) ?Span {
    assert(context.front.language == .zig);
    assert(binding.name.end() <= context.source.len);

    if (binding.class == .parameter) {
        const enclosing = context.function_at(binding.name.offset) orelse return null;
        const function = enclosing.as_function() orelse return null;
        const wanted = context.span_text(binding.name);
        var parameters = function.parameters();

        for (0..enclosing.node_count()) |_| {
            const parameter = parameters.next() orelse return null;
            const name = parameter.name orelse continue;
            if (!std.mem.eql(u8, context.front_text(name), wanted)) continue;
            return parameter.type_span;
        }

        return null;
    }

    if (binding.node >= context.front.node_count()) return null;

    const declaration = context.view(binding.node).as_declaration() orelse return null;
    const typed = declaration.type_of() orelse return null;

    return typed.span();
}

fn zig_base_type_span(context: *const Context, span: Span) ?Span {
    assert(span.end() <= context.source.len);
    assert(context.front.language == .zig);

    const tokens = context.tokens_in(span);
    var first: ?Token = null;
    var last: ?Token = null;
    var skipping = true;
    var depth: u32 = 0;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (skipping) {
            if (depth > 0) {
                if (token.opens_a_group_or_block()) depth += 1;
                if (token.closes_a_group_or_block()) depth -|= 1;

                continue;
            }

            const text = context.text(token);
            if (token.is_punctuation(.star)) continue;
            if (std.mem.eql(u8, text, "?")) continue;
            if (scan.word_in(&zig_pointer_qualifiers, text)) continue;
            if (std.mem.eql(u8, text, "align")) continue;
            if (std.mem.eql(u8, text, "addrspace")) continue;

            if (token.opens_a_group_or_block()) {
                depth += 1;

                continue;
            }

            skipping = false;
            first = token;
        }

        last = token;
    }

    const opened = first orelse return null;
    const closed = last.?;

    assert(closed.end() >= opened.offset);

    return .between(.{ .start = opened.offset, .stop = closed.end() });
}

fn zig_call_callee(call: Call) ?ZigView {
    assert(call.view == .zig);
    assert(call.view.category() == .call);

    const zig_call = call.view.zig.as_call() orelse return null;
    return zig_call.callee();
}

fn is_qualified_zig_callee(callee: ZigView) bool {
    assert(callee.index() < callee.tree.count());
    assert(callee.token_start() <= callee.token_end());

    return switch (callee.kind()) {
        .enum_literal, .field_access => true,
        else => false,
    };
}

fn argument_at(call: Call, options: struct { count: u32, wanted: u32 }) ?View {
    assert(call.view.category() == .call);
    assert(options.wanted < options.count);
    assert(options.count <= call.view.node_count());

    var arguments = call.arguments();
    var found: ?View = null;

    for (0..options.count) |position| {
        const argument = arguments.next() orelse return null;
        if (position == options.wanted) found = argument;
    }

    if (arguments.next() != null) return null;
    return found;
}

pub fn passes_a_tuple(call: Call) bool {
    assert(call.view.category() == .call);
    assert(call.view.index() < call.view.node_count());

    var arguments = call.arguments();

    for (0..call.view.node_count()) |_| {
        const argument = arguments.next() orelse return false;
        if (zig_argument_is_tuple(argument)) return true;
    }

    return false;
}

fn zig_argument_is_tuple(argument: View) bool {
    assert(argument == .zig);
    assert(argument.index() < argument.node_count());

    var held = argument.zig;

    for (0..alias_step_max) |_| {
        if (held.kind() != .grouped_expression) break;

        held = held.child_first() orelse return false;
    }

    return held.kind() == .array_init_dot and held.child_first() != null;
}

fn passes_format_arguments(
    context: *const Context,
    call: Call,
    span: Span,
    options: struct { count: u32, index: u32 },
    previous: ?View,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(span.end() <= context.source.len);
    assert(options.index < options.count);
    if (previous) |before| assert(before.index() > call.view.index());

    if (context.front.language != .zig) return false;
    if (!is_bare_dot_braces(context, span)) return false;

    const before = previous orelse return false;
    if (!carries_text(context, before)) return false;

    if (names_a_sentinel_format_call(context, call)) {
        return options.index + 2 == options.count;
    }

    if (options.index + 1 != options.count) return false;
    return names_a_format_call(context, call);
}

fn names_a_sentinel_format_call(context: *const Context, call: Call) bool {
    assert(call.view.span().end() <= context.source.len);

    const named = call.name_token() orelse return false;
    const name = naming.name_of(context, context.front_token(named));

    assert(named < context.front.tokens().len);

    return scan.word_in(&sentinel_format_names, name);
}

fn is_bare_dot_braces(context: *const Context, span: Span) bool {
    assert(span.end() <= context.source.len);

    const prefix = prefix_before_suffix(context, span, dot_braces) orelse return false;

    assert(prefix.len < span.length);

    return scan.trim_ascii(prefix).len == 0;
}

fn names_a_format_call(context: *const Context, call: Call) bool {
    assert(call.view.span().end() <= context.source.len);

    const named = call.name_token() orelse return false;
    const name = naming.name_of(context, context.front_token(named));

    assert(named < context.front.tokens().len);

    if (name.len == 0) return false;
    if (scan.word_in(&format_names, name)) return true;

    for (format_markers) |marker| {
        if (contains_ascii_caseless(&.{ .haystack = name, .needle = marker })) return true;
    }

    if (!scan.word_in(&format_count_names, name)) return false;

    const start = call.view.span().offset;
    const end = context.front_token(named).offset;
    if (start >= end) return false;

    return contains_ascii_caseless(&.{
        .haystack = context.source[start..end],
        .needle = format_markers[0],
    });
}

fn contains_ascii_caseless(
    options: *const struct { haystack: []const u8, needle: []const u8 },
) bool {
    assert(options.needle.len > 0);
    assert(options.haystack.len <= std.math.maxInt(u32));

    if (options.haystack.len < options.needle.len) return false;

    const limit = options.haystack.len - options.needle.len + 1;

    for (0..limit) |offset| {
        const slice = options.haystack[offset .. offset + options.needle.len];
        if (std.ascii.eqlIgnoreCase(slice, options.needle)) return true;
    }

    return false;
}

fn builds_an_instance(context: *const Context, call: Call) bool {
    assert(call.view.span().end() <= context.source.len);

    if (!context.conventions.options_pass_by_keyword) return false;

    const name = call.name_text(context.source) orelse return false;

    assert(name.len <= context.source.len);

    if (name.len == 0) return false;
    if (shape.names_a_type(context, name)) return true;
    if (support.names_the_data_model(context, name)) return true;

    for (context.conventions.class_name_suffixes) |suffix| {
        assert(suffix.len > 0);

        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn completes_a_pair(context: *const Context, argument: View, previous: ?View) bool {
    assert(argument.span().end() <= context.source.len);
    if (previous) |present| assert(present.span().end() <= context.source.len);

    if (!context.conventions.options_pass_by_keyword) return false;

    const held = previous orelse return false;

    if (!is_python_empty_dictionary_call(context, argument)) {
        const span_argument = argument.span();
        const head = prefix_before_suffix(context, span_argument, empty_braces) orelse return false;
        if (scan.trim_ascii(head).len != 0) return false;
    }

    if (is_python_empty_dictionary_call(context, held)) return true;

    const span = held.span();
    const open = context.lexer_index_from(span.offset);

    assert(span.end() <= context.source.len);

    if (open >= context.tokens.len) return false;

    const opener = context.tokens[open];
    if (!opener.opens_a_group_or_block()) return false;

    const close = context.pairs.partner_of(open) orelse return false;

    assert(close > open);

    if (context.tokens[close].end() != span.end()) return false;

    if (opener.is_punctuation(.paren_open)) {
        return is_a_tuple(context, .{ .close = close, .open = open });
    }

    if (std.mem.eql(u8, context.text(opener), list_opener)) return true;
    return close == open + 1;
}

fn is_python_empty_dictionary_call(context: *const Context, argument: View) bool {
    assert(argument.span().end() <= context.source.len);

    if (argument != .python) return false;

    var current = argument;

    for (0..alias_step_max) |_| {
        if (current.python.kind() != .parenthesized) break;

        current = current.child_first() orelse return false;
    }

    if (current.category() != .call) return false;

    const call = current.as_call() orelse return false;
    var arguments = call.arguments();
    if (arguments.next() != null) return false;

    const callee = call.callee() orelse return false;
    if (callee.python.kind() != .name_node) return false;
    if (!std.mem.eql(u8, callee.text(context.source), "dict")) return false;
    return context.front.bindings().reference_bound_named(callee.span()) == null;
}

fn is_a_tuple(context: *const Context, options: struct { close: u32, open: u32 }) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    if (options.close == options.open + 1) return true;

    var depth: u32 = 0;

    for (context.tokens[options.open + 1 .. options.close]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return true;
    }

    return false;
}

fn forwards_its_arguments(context: *const Context, call: Call, previous: ?View) bool {
    assert(call.view.span().end() <= context.source.len);
    if (previous) |present| assert(present.span().end() <= context.source.len);

    const functions = context.conventions.argument_tuple_functions;
    if (functions.len == 0) return false;

    const before = previous orelse return false;
    if (std.mem.startsWith(u8, before.text(context.source), path_separator)) return false;

    const named = call.name_token() orelse return false;
    const start = call.view.span().offset;
    const end = context.front_token(named).end();

    assert(start < end);
    assert(end <= context.source.len);

    const path = context.source[start..end];

    for (functions) |function| {
        assert(function.len > 0);

        if (!std.mem.endsWith(u8, path, function)) continue;

        const head = path[0 .. path.len - function.len];
        if (head.len == 0) return true;
        if (std.mem.endsWith(u8, head, path_separator)) return true;
    }

    return false;
}

fn filled(
    context: *const Context,
    call: Call,
    options: struct { count: u32, index: u32 },
) Filled {
    assert(call.view.span().end() <= context.source.len);
    assert(options.index < options.count);

    if (context.front.language == .zig) {
        if (zig_is_imported_call(context, call)) return .unfit;
    }

    const name = call.name_text(context.source) orelse return .unfit;
    if (name.len == 0) return .unfit;

    const functions = context.tables.functions();
    var found: Filled = .unfit;

    for (context.tables.rows_named(name)) |position| {
        const row = &functions[position];
        if (!std.mem.eql(u8, context.span_text(row.name), name)) continue;

        const function = context.view(row.node).as_function() orelse continue;

        const held = if (context.conventions.options_pass_by_keyword)
            filled_by_name(context, call, function, options.index)
        else
            filled_by_type(context, function, .{ .count = options.count, .index = options.index });

        switch (held) {
            .options => return .options,
            .unfit => {},
            .value => found = .value,
        }
    }

    return found;
}

fn zig_is_imported_call(context: *const Context, call: Call) bool {
    assert(context.front.language == .zig);
    assert(call.view.category() == .call);

    const callee = zig_call_callee(call) orelse return false;
    if (callee.kind() != .field_access) return false;

    var held = callee;

    for (0..alias_step_max * 2) |_| {
        switch (held.kind()) {
            .builtin_call => {
                const first = held.token_first(.builtin) orelse return false;
                return std.mem.eql(u8, context.front_text(first), import_builtin);
            },
            .call => {
                const scoped = (View{ .zig = held }).as_call() orelse return false;
                const named = scoped.name_token() orelse return false;
                if (!std.mem.eql(u8, context.front_text(named), log_scope_name)) return false;

                held = held.child_first() orelse return false;
            },
            .field_access, .grouped_expression => held = held.child_first() orelse return false,
            .identifier_node => {
                const bound = bound_constant_value(context, .{ .zig = held }) orelse return false;

                held = bound.zig;
            },
            else => return false,
        }
    }

    return false;
}

fn filled_by_name(context: *const Context, call: Call, function: Function, index: u32) Filled {
    assert(call.view.span().end() <= context.source.len);
    assert(function.view.span().end() <= context.source.len);
    assert(index < call.view.node_count());

    if (spreads_before(context, call, index)) return .unfit;

    var parameters = function.parameters();
    var position: u32 = 0;

    for (0..function.view.node_count()) |ordinal| {
        const parameter = parameters.next() orelse break;
        const named = parameter.name orelse break;
        const name = context.front_text(named);

        assert(position <= ordinal);

        if (ordinal == 0) {
            if (scan.word_listed(context.conventions.receiver_names, name)) continue;
        }

        if (parameter.variadic) {
            if (shape.preceded_by(context, parameter, keyword_spread)) return .unfit;
            return .value;
        }

        if (position == index) return if (names_options(name)) .options else .value;

        position += 1;
    }

    return .unfit;
}

fn names_options(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    for (option_parameter_suffixes) |suffix| {
        assert(suffix.len > 0);

        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn spreads_before(context: *const Context, call: Call, index: u32) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(index < call.view.node_count());

    var arguments = call.arguments();

    for (0..index) |_| {
        const argument = arguments.next() orelse break;
        if (std.mem.startsWith(u8, argument.text(context.source), argument_spread)) return true;
    }

    return false;
}

fn filled_by_type(
    context: *const Context,
    function: Function,
    options: struct { count: u32, index: u32 },
) Filled {
    assert(function.view.span().end() <= context.source.len);
    assert(options.index < options.count);

    var counted = function.parameters();
    var declared: u32 = 0;

    for (0..function.view.node_count()) |_| {
        _ = counted.next() orelse break;

        declared += 1;
    }

    if (declared < options.count) return .unfit;
    if (declared > options.count + 1) return .unfit;

    const target = options.index + declared - options.count;
    var parameters = function.parameters();

    assert(target < declared);

    for (0..target + 1) |position| {
        const parameter = parameters.next() orelse return .unfit;

        if (position < target) continue;
        if (parameter.variadic) return .unfit;
        if (takes_an_argument_tuple(context, &parameter)) return .value;
        if (takes_options_type(context, &parameter)) return .options;
        return .unfit;
    }

    return .unfit;
}

fn takes_options_type(context: *const Context, parameter: *const Parameter) bool {
    assert(parameter.span.end() <= context.source.len);
    assert(!parameter.variadic);

    if (context.front.language != .zig) return true;

    var current = parameter.type_of orelse return false;

    for (0..alias_step_max) |_| {
        assert(current == .zig);

        switch (current.zig.kind()) {
            .grouped_expression => {
                current = current.child_first() orelse return false;
            },
            .identifier_node => {
                const name = scan.trim_ascii(current.text(context.source));
                if (name.len == 0) return false;
                if (support.is_primitive_type(context, name)) return false;

                current = bound_constant_value(context, current) orelse return true;
            },
            .field_access => {
                current = zig_field_access_member(context, current) orelse return true;
            },
            .call => return true,
            .container_decl => return current.zig.token_first(.struct_keyword) != null,
            else => return false,
        }
    }

    return false;
}

fn takes_an_argument_tuple(context: *const Context, parameter: *const Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    const span = parameter.type_span orelse return false;
    if (std.mem.eql(u8, context.span_text(span), any_type)) return true;

    const typed = parameter.type_of orelse return false;
    if (is_empty_zig_struct_type(context, typed)) return true;

    const call = typed.as_call() orelse return false;
    const named = call.name_token() orelse return false;

    assert(named < context.front.tokens().len);

    return std.mem.eql(u8, context.front_text(named), argument_tuple_type);
}

fn is_empty_zig_struct_type(context: *const Context, typed: View) bool {
    assert(typed.span().end() <= context.source.len);
    assert(typed.index() < context.front.node_count());

    if (context.front.language != .zig) return false;

    var current = typed;

    for (0..alias_step_max) |_| {
        if (is_empty_zig_struct(current)) return true;

        assert(current == .zig);

        switch (current.zig.kind()) {
            .grouped_expression => {
                current = current.child_first() orelse return false;

                continue;
            },
            .field_access => {
                current = zig_field_access_member(context, current) orelse return false;

                continue;
            },
            else => {},
        }

        if (current.category() == .name) {
            current = bound_constant_value(context, current) orelse return false;

            continue;
        }

        return false;
    }

    return false;
}

fn is_empty_zig_struct(node: View) bool {
    assert(node.index() < node.node_count());

    if (node != .zig) return false;
    if (node.zig.kind() != .container_decl) return false;
    if (node.zig.token_first(.struct_keyword) == null) return false;

    var children = node.children();

    assert(children.remaining < node.node_count());

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.zig.kind() == .container_field) return false;
    }

    return true;
}

fn bound_constant_value(context: *const Context, name: View) ?View {
    assert(name.category() == .name);
    assert(name.span().end() <= context.source.len);

    const index = shape.binding_of(context, name.span()) orelse return null;
    const binding = context.front.bindings().at(index);
    if (binding.node >= context.front.node_count()) return null;

    const declaration = context.view(binding.node).as_declaration() orelse return null;
    if (!declaration.is_constant()) return null;
    return declaration.value();
}

fn zig_field_access_member(context: *const Context, access: View) ?View {
    assert(access == .zig);
    assert(access.zig.kind() == .field_access);

    var fields: [alias_step_max][]const u8 = undefined;
    var field_count: u32 = 0;
    var base = access;

    for (0..alias_step_max) |_| {
        assert(base == .zig);

        switch (base.zig.kind()) {
            .field_access => {
                const member_position = base.zig.positions_of(.identifier).last() orelse {
                    return null;
                };

                fields[field_count] = context.front_text(member_position);
                field_count += 1;
                base = base.child_first() orelse return null;
            },
            .grouped_expression => base = base.child_first() orelse return null,
            else => break,
        }
    }

    if (field_count == 0) return null;
    if (base.zig.kind() == .field_access) return null;

    var container = zig_container_of(context, base) orelse return null;

    for (0..field_count) |step| {
        const name = fields[field_count - 1 - step];
        const value = zig_container_constant(context, container, name) orelse return null;
        if (step + 1 == field_count) return value;

        container = zig_container_of(context, value) orelse return null;
    }

    return null;
}

fn zig_container_of(context: *const Context, value: View) ?View {
    assert(value == .zig);
    assert(value.span().end() <= context.source.len);
    assert(value.index() < context.front.node_count());

    var current = value;

    for (0..alias_step_max) |_| {
        if (current.category() == .@"struct") return current;

        if (current.category() == .name) {
            current = bound_constant_value(context, current) orelse return null;

            continue;
        }

        assert(current == .zig);

        if (current.zig.kind() == .grouped_expression) {
            current = current.child_first() orelse return null;

            continue;
        }

        return null;
    }

    return null;
}

fn zig_container_constant(context: *const Context, container: View, name: []const u8) ?View {
    assert(container.category() == .@"struct");
    assert(name.len > 0);

    var children = container.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        if (!declaration.is_constant()) continue;

        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;
        return declaration.value();
    }

    return null;
}

fn takes_a_context(context: *const Context, call: Call) bool {
    assert(call.view.span().end() <= context.source.len);

    const suffixes = context.conventions.context_argument_suffixes;
    if (suffixes.len == 0) return false;

    const name = call.name_text(context.source) orelse return false;

    assert(name.len <= context.source.len);

    for (suffixes) |suffix| {
        assert(suffix.len > 0);

        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn takes_a_value(context: *const Context, call: Call, index: u32) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(index < call.view.node_count());

    const name = call.name_text(context.source) orelse return false;

    assert(name.len <= context.source.len);

    if (scan.word_listed(context.conventions.value_argument_functions, name)) return true;

    if (context.front.language == .zig) {
        if (scan.word_in(&zig_value_functions, name)) return true;
    }

    if (index != 1) return false;
    return scan.word_listed(context.conventions.value_pair_functions, name);
}

fn compares_values(context: *const Context, call: Call) bool {
    assert(call.view.span().end() <= context.source.len);

    const name = call.name_text(context.source) orelse return false;

    assert(name.len <= context.source.len);

    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, zig_equal_word)) return true;
    return support.names_a_value_comparison(name);
}

fn arguments_count(call: Call) u32 {
    assert(call.view.category() == .call);

    var arguments = call.arguments();
    var count: u32 = 0;

    for (0..call.view.node_count()) |_| {
        _ = arguments.next() orelse break;

        count += 1;
    }

    assert(count <= call.view.node_count());

    return count;
}

fn carries_text(context: *const Context, argument: View) bool {
    assert(argument.span().end() <= context.source.len);
    assert(argument.index() < context.front.node_count());

    var stack: [text_walk_max]View = undefined;
    var count: u32 = 1;

    stack[0] = argument;

    for (0..text_walk_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const node = stack[count];
        if (is_text_literal(context, node)) return true;

        if (node == .zig) {
            switch (node.zig.kind()) {
                .grouped_expression => {
                    if (node.child_first()) |inner| push_view(&stack, &count, inner);

                    continue;
                },
                .array_cat => {
                    var children = node.children();

                    for (0..children.remaining) |_| {
                        const child = children.next() orelse break;

                        push_view(&stack, &count, child);
                    }

                    continue;
                },
                .field_access => {
                    if (zig_field_access_member(context, node)) |value| {
                        push_view(&stack, &count, value);
                    }

                    continue;
                },
                else => {},
            }
        }

        if (node.category() == .name) {
            if (bound_constant_value(context, node)) |value| push_view(&stack, &count, value);
        }
    }

    return false;
}

fn push_view(stack: *[text_walk_max]View, count: *u32, view: View) void {
    assert(count.* <= text_walk_max);
    assert(view.index() < view.node_count());

    if (count.* == text_walk_max) return;

    stack[count.*] = view;
    count.* += 1;
}

fn is_text_literal(context: *const Context, argument: View) bool {
    assert(argument.span().end() <= context.source.len);

    const constant = argument.as_constant() orelse return false;

    assert(constant.view.index() == argument.index());

    return switch (constant.literal_class(context.source)) {
        .bytes, .template, .text => true,
        .boolean, .character, .nil, .number, .other, .regex => false,
    };
}

fn names_empty_options(context: *const Context, argument: View, count: u32, last: bool) bool {
    assert(argument.span().end() <= context.source.len);
    assert(count <= context.front.node_count());

    const span = argument.span();

    if (is_python_empty_dictionary_call(context, argument)) return last and count >= 2;

    for (context.conventions.empty_option_suffixes) |suffix| {
        if (matches_option_suffix(context, &.{
            .count = count,
            .last = last,
            .span = span,
            .suffix = suffix,
        })) return true;
    }

    if (context.front.language != .zig) return false;

    return matches_option_suffix(context, &.{
        .count = count,
        .last = last,
        .span = span,
        .suffix = empty_braces,
    });
}

fn matches_option_suffix(
    context: *const Context,
    options: *const struct { count: u32, last: bool, span: Span, suffix: []const u8 },
) bool {
    assert(options.suffix.len > 0);
    assert(options.span.end() <= context.source.len);

    const prefix = prefix_before_suffix(context, options.span, options.suffix) orelse return false;
    const raw_head = scan.trim_ascii(prefix);
    const has_reference = std.mem.startsWith(u8, raw_head, "&");

    if (has_reference) {
        if (context.front.language == .zig) return false;
    }

    const head = strip_reference_prefix(context, raw_head);
    if (!is_a_path(head)) return false;

    if (head.len == 0) {
        if (has_reference) return false;
        if (std.mem.startsWith(u8, options.suffix, "::")) return false;

        if (std.mem.eql(u8, options.suffix, empty_braces)) {
            if (!context.conventions.empty_braces_spell_options) return false;
            if (!options.last) return false;
            if (options.count < 2) return false;
        }

        return true;
    }

    const word = if (std.mem.findLastAny(u8, head, ".:")) |at| head[at + 1 ..] else head;

    assert(word.len <= head.len);

    if (context.front.language == .rust) {
        if (std.mem.startsWith(u8, options.suffix, "::")) {
            if (std.mem.eql(u8, word, default_type_names[0])) return true;
        }
    }

    for (option_type_suffixes) |named| {
        if (std.mem.endsWith(u8, word, named)) return true;
    }

    return false;
}

fn strip_reference_prefix(context: *const Context, head: []const u8) []const u8 {
    assert(head.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, head, "&")) return head;

    var rest = scan.trim_ascii(head[1..]);

    if (context.front.language == .rust) {
        if (std.mem.startsWith(u8, rest, "mut")) {
            const after = rest[3..];

            if (after.len > 0) {
                if (scan.is_ascii_whitespace(after[0])) {
                    rest = scan.trim_ascii(after);
                }
            }
        }
    }

    assert(rest.len <= head.len);

    return rest;
}

fn is_a_path(head: []const u8) bool {
    assert(head.len <= std.math.maxInt(u32));

    for (head) |byte| {
        if (scan.is_identifier_part(byte)) continue;
        if (std.mem.findScalar(u8, option_path_bytes, byte) == null) return false;
    }

    assert(std.mem.findScalar(u8, head, ' ') == null);

    return true;
}

fn prefix_before_suffix(context: *const Context, span: Span, suffix: []const u8) ?[]const u8 {
    assert(span.end() <= context.source.len);
    assert(suffix.len > 0);

    const tokens = context.tokens_in(span);
    var wanted = suffix.len;
    var cursor = tokens.len;

    for (0..tokens.len) |_| {
        if (cursor == 0) break;

        cursor -= 1;

        const token = tokens[cursor];
        if (!Token.is_significant(token.kind)) continue;

        const part = context.text(token);
        var offset = part.len;

        for (0..part.len) |_| {
            if (offset == 0) break;
            if (wanted == 0) break;

            offset -= 1;
            wanted -= 1;

            if (part[offset] != suffix[wanted]) return null;
        }

        if (wanted == 0) {
            const split = token.offset + @as(u32, @intCast(offset));

            assert(split >= span.offset);
            assert(split <= span.end());

            return context.source[span.offset..split];
        }
    }

    return null;
}

fn report_default_struct_updates(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;
    if (tokens.len < 2) return;

    for (0..tokens.len - 1) |position| {
        const index: u32 = @intCast(position);
        if (!tokens[index].is_punctuation(.dot)) continue;
        if (!std.mem.eql(u8, context.text(tokens[index]), update_marker)) continue;
        if (tokens[index + 1].kind != .identifier) continue;

        const close = default_call_end(context, index + 1) orelse continue;

        assert(close > index);
        assert(tokens[close].is_punctuation(.paren_close));

        if (!names_an_options_type(context, close - 4)) continue;

        sink.report(
            .between(.{ .start = tokens[index].offset, .stop = tokens[close].end() }),
            "the literal fills its remaining fields from the defaults; spell every field",
        );
    }
}

fn names_an_options_type(context: *const Context, named: u32) bool {
    assert(named < context.tokens.len);

    const token = context.tokens[named];
    const name = context.text(token);

    assert(token.kind == .identifier);
    assert(name.len > 0);

    if (scan.word_in(&default_type_names, name)) return true;

    for (option_type_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn default_call_end(context: *const Context, start: u32) ?u32 {
    assert(start <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = start;

    assert(start < tokens.len);

    for (0..option_path_segments_max) |_| {
        if (cursor + 2 >= tokens.len) break;
        if (!context.is_path_separator(tokens[cursor + 1])) break;
        if (tokens[cursor + 2].kind != .identifier) break;

        cursor += 2;
    }

    if (cursor == start) return null;
    if (!std.mem.eql(u8, context.text(tokens[cursor]), default_word)) return null;
    if (cursor + 2 >= tokens.len) return null;
    if (!tokens[cursor + 1].is_punctuation(.paren_open)) return null;
    if (!tokens[cursor + 2].is_punctuation(.paren_close)) return null;

    assert(cursor > start);

    return cursor + 2;
}

test "an odin empty literal without a type name is a value rather than options" {
    const bare = "package fixture\n\nrun :: proc(items: []int) {\n    collect(items, {})\n}\n";

    const typed = "package fixture\n\nrun :: proc(items: []int) {\n" ++
        "    collect(items, Options{})\n}\n";

    try testing.expect_quiet(@This(), .odin, bare);

    var findings = try testing.analyze(@This(), .odin, typed);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a struct update from the defaults is reported" {
    const source = "fn f() -> Style {\n    Style { bold: true, ..Default::default() }\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 2, 25 }});
}

test "a struct update from a named type reports only for an options type" {
    const source = "fn f() -> Profile {\n    Profile {\n        name: 1,\n" ++
        "        ..Profile::default()\n    }\n}\n\nfn g() -> Options {\n    Options {\n" ++
        "        name: 1,\n        ..Self::default()\n    }\n}\n\nfn h() -> RenderOptions {\n" ++
        "    RenderOptions {\n        name: 1,\n        ..RenderOptions::default()\n    }\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 11, 9 }, .{ 18, 9 } });
}

test "an empty literal between other arguments still reports" {
    const source = "fn run(value: Value, writer: Writer) !void {\n" ++
        "    try std.json.stringify(value, .{}, writer);\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 35 }});
}

test "an empty literal to a context method builds the context" {
    const source = "fn run(map: *Map) void {\n    _ = map.getContext(1, .{});\n" ++
        "    _ = map.getAdapted(1, .{});\n    _ = map.fetch(1, .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 4, 22 }});
}

test "an empty literal stored into a container is a value rather than options" {
    const source = "fn run(map: *Map, list: *List) !void {\n" ++
        "    _ = try map.getOrPutValue(gpa, 1, .{});\n    try list.append(gpa, .{});\n" ++
        "    _ = try map.fetch(gpa, 1, .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 4, 31 }});
}

test "an empty literal a zig builtin stores is a value rather than options" {
    const source = "fn run(tag: Tag) void {\n    var cells: [4]Cell = @splat(.{});\n" ++
        "    const held: Held = @unionInit(Held, @tagName(tag), .{});\n" ++
        "    _ = .{ cells, held };\n    _ = pool.fetch(.{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 5, 20 }});
}

test "a rust conversion takes the value it converts rather than options" {
    const source = "fn run() {\n    let full = Value::try_from(FullConfig::default());\n" ++
        "    let held = Held::from(Options::default());\n" ++
        "    configure(Options::default());\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 4, 15 }});
}

test "an empty literal filling an anytype parameter is an empty tuple rather than options" {
    const source = "fn err(p: *Parser, token: u32, args: anytype) void {\n    _ = p;\n" ++
        "    _ = token;\n    _ = args;\n}\n\nfn open(p: *Parser, options: Options) void {\n" ++
        "    _ = p;\n    _ = options;\n}\n\nfn run(p: *Parser) void {\n    p.err(1, .{});\n" ++
        "    p.open(.{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 14, 12 }});
}

test "an empty literal an anytype might fill reports while a namesake declares a type there" {
    const source = "fn write(w: *Writer, args: anytype) void {\n    _ = w;\n    _ = args;\n}\n\n" ++
        "const Value = struct {\n    fn write(value: Value, options: Options) void {\n" ++
        "        _ = value;\n        _ = options;\n    }\n};\n\n" ++
        "fn run(value: Value) void {\n    value.write(.{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 14, 17 }});
}

test "an empty literal a comparison is handed is the value it compares" {
    const python = "def run(self, form, url):\n    self.assertEqual(form.errors, {})\n" ++
        "    self.assertNotEqual(form.data, {})\n    configure(url, {})\n";

    const javascript = "function run(result, url) {\n    assert.deepEqual(result, {});\n" ++
        "    configure(url, {});\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{.{ 4, 20 }});
    try testing.expect_anchors(@This(), .javascript, javascript, &.{.{ 3, 20 }});
}

test "an odin literal a value comparison is handed is the value it compares" {
    const source = "package p\n\nrun :: proc(t: ^testing.T, rex: Regex) {\n" ++
        "\ttesting.expect_value(t, rex.flags, regex.Flags{})\n" ++
        "\tcompile(rex.pattern, regex.Flags{})\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 5, 23 }});
}

test "an empty dict after an argument tuple is the keyword half of the pair" {
    const source = "def run(middleware, request, view, args):\n" ++
        "    middleware.process_view(request, view, (), {})\n" ++
        "    record((request,), {})\n    middleware.process_view(request, view, args, {})\n" ++
        "    record((request), {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 4, 50 }, .{ 5, 23 } });
}

test "a default a python mapping returns or stores is a value rather than options" {
    const source = "def run(cache, requested, name, url):\n    cache.setdefault(name, {})\n" ++
        "    requested.get(name, {})\n    configure(url, {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 4, 20 }});
}

test "an empty literal first among arguments still reports" {
    const source = "fn run() void {\n    _ = std.Thread.spawn(.{}, work, .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 26 }});
}

test "a zig argument tuple for the function before it is no options" {
    const source = "fn run(io: Io, gpa: Allocator, group: *Io.Group) !void {\n" ++
        "    @call(.auto, work, .{});\n" ++
        "    const thread = try std.Thread.spawn(.{}, work, .{});\n" ++
        "    const second: Thread = try .spawn(.{}, work, .{});\n" ++
        "    _ = io.async(closure.work, .{});\n" ++
        "    _ = try io.concurrent(work, .{});\n" ++
        "    group.async(io, work, .{});\n" ++
        "    try std.testing.checkAllAllocationFailures(gpa, work, .{});\n" ++
        "    thread.join();\n    second.join();\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 3, 41 }, .{ 4, 39 } });
}

test "an options literal after a function that is not forwarded to still reports" {
    const source = "fn run(gpa: Allocator, server: *Server, pool: *Pool) !void {\n" ++
        "    try std.testing.fuzz(gpa, work, .{});\n" ++
        "    try server.spawn(gpa, .{});\n" ++
        "    try pool.async(.{}, .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 2, 37 },
        .{ 3, 27 },
        .{ 4, 20 },
        .{ 4, 25 },
    });
}

test "a parameter typed by the arguments of a function takes a tuple" {
    const source = "fn start(task: anytype, args: std.meta.ArgsTuple(@TypeOf(task))) void {\n" ++
        "    _ = args;\n}\n\nfn open(path: Path, options: OptionsOf(Path)) void {\n" ++
        "    _ = path;\n    _ = options;\n}\n\nfn run(path: Path) void {\n" ++
        "    start(work, .{});\n    open(path, .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 12, 16 }});
}

test "a dict that builds a python instance is data" {
    const source = "def run(self, form_class, request, user, url):\n" ++
        "    RequestContext(request, {})\n    auth.SetPasswordForm(user, {})\n" ++
        "    form_class(user, {})\n    super().__init__(user, {})\n    configure(url, {})\n" ++
        "\n\ndef build(cls, user):\n    return cls(user, {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 6, 20 }});
}

test "a dict that a python request or template carries is data" {
    const source = "def run(self, request, url, name):\n    self.client.post(url, {})\n" ++
        "    requests.put(url, {})\n    render(request, name, {})\n" ++
        "    loader.render_to_string(name, {})\n    configure(url, {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 6, 20 }});
}

test "a dict that a python builtin or container takes is a value" {
    const source = "def run(code, held, name, rows, url):\n    exec(code, {})\n" ++
        "    eval(code, {})\n    getattr(held, name, {})\n    setattr(held, name, {})\n" ++
        "    next(rows, {})\n    held.pop(name, {})\n    rows.insert(0, {})\n" ++
        "    dict.fromkeys(rows, {})\n    functools.reduce(merge, rows, {})\n" ++
        "    configure(url, {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 11, 20 }});
}

test "an empty dict after a list or another empty dict is half of a pair" {
    const python = "def run(backend, task, names, tree):\n    backend.enqueue(task, [], {})\n" ++
        "    backend.enqueue(task, [names], {})\n    traverse(tree, {}, {})\n" ++
        "    backend.enqueue(task, names[0], {})\n    traverse(tree, {task: 1}, {})\n";

    const javascript = "function run(node) {\n    mount(node, [], {});\n" ++
        "    mount(node, {}, {});\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 5, 37 }, .{ 6, 31 } });
    try testing.expect_anchors(@This(), .javascript, javascript, &.{ .{ 2, 21 }, .{ 3, 21 } });
}

test "a comparison helper named around a python keyword compares values" {
    const source = "def run(rows, url):\n    eq_(rows, {})\n    ne_(rows, {})\n" ++
        "    is_(rows, {})\n    configure(url, {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 5, 20 }});
}

test "a python parameter the file declares says whether a dict is options" {
    const source = "def configure(url, options):\n    return (url, options)\n\n\n" ++
        "def index(request, rows, page=1):\n    return (request, rows, page)\n\n\n" ++
        "class Loader:\n    def load(self, name, values):\n        return (name, values)\n\n" ++
        "    def open(self, name, extra_kwargs):\n        return (name, extra_kwargs)\n\n\n" ++
        "def collect(first, *rest):\n    return (first, rest)\n\n\n" ++
        "def run(loader, parts, url):\n    configure(url, {})\n    index(url, {})\n" ++
        "    loader.load(url, {})\n    loader.open(url, {})\n    collect(url, {})\n" ++
        "    index(*parts, {})\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 22, 20 },
        .{ 25, 22 },
        .{ 27, 19 },
    });
}

test "a value a javascript container stores or folds into is no options" {
    const source = "function run(rows, merge, key, url) {\n    rows.reduce(merge, {});\n" ++
        "    rows.reduceRight(merge, {});\n    rows.set(key, {});\n" ++
        "    cookies.set(key, url, {});\n    configure(url, {});\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{ .{ 5, 27 }, .{ 6, 20 } });
}

test "a zig typed empty options literal reports while non-options types stay quiet" {
    const source = "fn run(path: []const u8) void {\n" ++
        "    open(path, Options{});\n    lib.open(path, lib.Options{});\n" ++
        "    lib.serve(lib.Server.Config{});\n    draw(Point{});\n" ++
        "    take(&Options{});\n    pass({});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 2, 16 },
        .{ 3, 20 },
        .{ 4, 15 },
    });
}

test "a zig empty literal after a string reports unless it is a format call" {
    const source = "fn open(path: []const u8, options: Options) void {\n    _ = path;\n" ++
        "    _ = options;\n}\n\nfn run(io: Io, dir: Dir, names: Names, lib: Lib) void {\n" ++
        "    dir.access(io, \"config.zon\", .{});\n    open(\"config.zon\", .{});\n" ++
        "    lib.open(names.get(\"a\"), .{});\n    lib.add(.{ .name = \"a\" }, .{});\n" ++
        "    std.debug.print(\"ready\", .{});\n    std.log.info(\"x\", .{});\n" ++
        "    std.debug.print(head ++ \"tail\", .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 7, 34 },
        .{ 8, 24 },
        .{ 9, 30 },
        .{ 10, 31 },
    });
}

test "a zig value stored by memset, appendNTimes, fetchPut, store, initFill, or as is quiet" {
    const source = "fn run(gpa: Allocator, rows: *List, map: *Map, atomic: *Atomic) !void {\n" ++
        "    @memset(rows, .{});\n    try rows.appendNTimes(gpa, .{}, 4);\n" ++
        "    _ = try map.fetchPut(gpa, 1, .{});\n    atomic.store(.{}, .release);\n" ++
        "    const arr = EnumArray.initFill(.{});\n    const flags = @as(lib.Flags, .{});\n" ++
        "    _ = .{ arr, flags };\n    _ = pool.fetch(.{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 9, 20 }});
}

test "a zig eql call compares values rather than taking options" {
    const source = "fn run(flags: Flags) bool {\n    const a = flags.eql(.{});\n" ++
        "    const b = std.meta.eql(flags, .{});\n    open(flags, .{});\n" ++
        "    return a and b;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 4, 17 }});
}

test "a zig format constant and a zero-field struct parameter are quiet" {
    const source = "const usage = \"usage: app\\n\";\nconst Empty = struct {};\n\n" ++
        "fn work(count: u32, held: Empty) void {\n    _ = count;\n    _ = held;\n}\n\n" ++
        "const Filled = struct {\n    flag: bool = false,\n};\n\n" ++
        "fn apply(count: u32, held: Filled) void {\n    _ = count;\n    _ = held;\n}\n\n" ++
        "fn run() void {\n    std.debug.print(usage, .{});\n    work(1, .{});\n" ++
        "    apply(1, .{});\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 21, 14 }});
}

test "a zig empty literal is quiet when a sibling call passes a positional tuple" {
    const source = "fn run(bridge: Bridge, journal: *Journal, view: View, selector: Sel, " ++
        "width: f64, count: u32, self: *Emitter, value: u32) void {\n" ++
        "    _ = bridge.call(f64, view, bridge.selector(\"width\"), .{});\n" ++
        "    _ = bridge.call(void, view, selector, .{width});\n" ++
        "    journal.write(\"ready\", .{});\n" ++
        "    journal.write(\"read {d} bytes\", .{count});\n" ++
        "    emit(self, null, .{}, null);\n" ++
        "    emit(self, null, .{value}, null);\n}\n\n" ++
        "fn other(log: *Journal) void {\n    log.write(\"done\", .{});\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig sibling call with named fields or mismatched shape does not suppress empty options" {
    const named_fields = "fn run(dir: Dir) void {\n" ++
        "    dir.open(\"a\", .{ .mode = .read_only });\n" ++
        "    dir.open(\"b\", .{});\n}\n";

    const mixed_receivers = "fn run(journal: *Journal, file: File, count: u32) void {\n" ++
        "    journal.write(\"ready\", .{});\n" ++
        "    journal.write(\"read {d}\", .{count});\n" ++
        "    file.write(\"a\", .{ .append = true });\n" ++
        "    file.write(\"b\", .{});\n}\n";

    const mismatched_shape = "fn run(client: *Client, bridge: Bridge, view: View, sel: Sel, " ++
        "width: f64, count: u32) void {\n" ++
        "    send(\"a\", .{count});\n" ++
        "    client.send(\"b\", .{});\n" ++
        "    client.post(\"a\", .{count}, true);\n" ++
        "    client.post(\"b\", .{});\n" ++
        "    _ = bridge.call(void, view, sel, .{width});\n" ++
        "    _ = bridge.call(void, view, sel, Options{});\n}\n";

    try testing.expect_anchors(@This(), .zig, named_fields, &.{.{ 3, 19 }});
    try testing.expect_anchors(@This(), .zig, mixed_receivers, &.{.{ 5, 21 }});
    try testing.expect_anchors(@This(), .zig, mismatched_shape, &.{
        .{ 3, 22 },
        .{ 5, 22 },
        .{ 7, 38 },
    });
}

test "a zig sentinel format call or panicExtra takes an empty argument tuple" {
    const quiet = "const usage = \"a\";\n" ++
        "fn run(buffer: []u8, gpa: Allocator) !void {\n" ++
        "    _ = try std.fmt." ++ "bufPrintSentinel(buffer, \"a\", .{}, 0);\n" ++
        "    _ = try std.fmt." ++ "allocPrintSentinel(gpa, \"a\", .{}, 0);\n" ++
        "    _ = try std.mem.printSentinel(buffer, usage, .{}, 0);\n" ++
        "    _ = try gpa.printSentinel(\"a\", .{}, 0);\n" ++
        "    std.debug.panicExtra(null, \"a\", .{});\n" ++
        "}\n";

    const reported = "fn run(buffer: []u8, writer: Writer, fmt_arg: []const u8) !void {\n" ++
        "    _ = try std.fmt." ++ "bufPrintSentinel(buffer, \"a\", \"b\", .{});\n" ++
        "    _ = try std.fmt." ++ "bufPrintSentinel(buffer, fmt_arg, .{}, 0);\n" ++
        "    std.debug.panicExtra(.{}, \"a\", .{});\n" ++
        "    printWithOptions(\"a\", .{}, writer);\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, reported, &.{
        .{ 2, 56 },
        .{ 3, 55 },
        .{ 4, 26 },
        .{ 5, 27 },
    });
}

test "a zig named-field sibling does not outweigh a positional tuple sibling" {
    const source = "fn run(journal: *Journal, text: []const u8, count: u32) !void {\n" ++
        "    try journal.write(text, .{});\n" ++
        "    try journal.write(\"read {d} bytes\", .{count});\n" ++
        "    try journal.write(\"read {[count]d} bytes\", .{ .count = count });\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig namesake call on another receiver is no sibling" {
    const json_format = "fn run(b: *Build, value: Value) void {\n" ++
        "    _ = std.json.fmt(value, .{});\n" ++
        "    _ = b.fmt(\"{s}\", .{\"x\"});\n}\n";

    const open_file = "fn run(dir: Dir, journal: *Journal, io: Io, path: []const u8) void {\n" ++
        "    _ = dir.openFile(io, path, .{});\n" ++
        "    _ = journal.openFile(io, \"x\", .{path});\n}\n";

    const parse_slice = "fn run(gpa: Allocator, list: *List, text: []const u8) void {\n" ++
        "    _ = std.json.parseFromSlice(u32, gpa, text, .{});\n" ++
        "    _ = list.parseFromSlice(u32, gpa, text, .{1});\n}\n";

    try testing.expect_anchors(@This(), .zig, json_format, &.{.{ 2, 29 }});
    try testing.expect_anchors(@This(), .zig, open_file, &.{.{ 2, 32 }});
    try testing.expect_anchors(@This(), .zig, parse_slice, &.{.{ 2, 49 }});
}

test "a zig empty literal holding only a comment still reports" {
    const commented = "fn run(b: *Build) void {\n    _ = b.lazyDependency(\"ghostty\", .{\n" ++
        "        // .simd = false,\n    });\n}\n";

    const filled_after_comment = "fn run(b: *Build) void {\n" ++
        "    _ = b.lazyDependency(\"ghostty\", .{\n        // enable simd\n" ++
        "        .simd = true,\n    });\n}\n";

    const format_commented = "fn run() void {\n    std.debug.print(\"ready\", .{\n" ++
        "        // none\n    });\n}\n";

    try testing.expect_anchors(@This(), .zig, commented, &.{.{ 2, 37 }});
    try testing.expect_quiet(@This(), .zig, filled_after_comment);
    try testing.expect_quiet(@This(), .zig, format_commented);
}

test "a zig namesake function with non-options parameters does not override exemptions" {
    const error_list = "const ErrorList = struct {\n" ++
        "    pub fn print(self: ErrorList, source: []const u8, file_path: ?[]const u8) !void {\n" ++
        "        _ = self;\n        _ = source;\n        _ = file_path;\n" ++
        "        std.debug.print(\"^\", .{});\n    }\n};\n";

    const shift_primitive = "fn shift(amount: u32) u32 {\n    return amount;\n}\n\n" ++
        "fn run(engine: *Engine) void {\n    engine.shift(.{});\n" ++
        "    engine.shift(.{3});\n}\n";

    const variable_arguments = "fn add(args: anytype) void {\n    _ = args;\n}\n\n" ++
        "extern fn add(count: c_int, ...) c_int;\n\nfn run() void {\n    add(.{});\n}\n";

    const imported_std = "const std = @import(\"std\");\n\nconst Logger = struct {\n" ++
        "    pub fn print(self: Logger, text: []const u8, options: Options) void {\n" ++
        "        _ = self;\n        _ = text;\n        _ = options;\n" ++
        "        std.debug.print(\"^\", .{});\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, error_list);
    try testing.expect_quiet(@This(), .zig, shift_primitive);
    try testing.expect_quiet(@This(), .zig, variable_arguments);
    try testing.expect_quiet(@This(), .zig, imported_std);
}

test "a javascript comma expression before empty braces is not a tuple" {
    const source = "function run(handler, first, second) {\n" ++
        "    return handler((first, second), {});\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 2, 37 }});
    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 2, 37 }});
}

test "a javascript bracket or wrapped callee name matches value and comparison exemptions" {
    const source = "declare const items: any;\ndeclare const store: any;\n" ++
        "declare const check: any;\n\n(items.reduce)(items.add, {});\n" ++
        "items.reduce!(items.add, {});\nitems[\"reduce\"](items.add, {});\n" ++
        "items[`reduce`](items.add, {});\n(store.set)(\"key\", {});\n" ++
        "store.set!(\"key\", {});\nstore[\"set\"](\"key\", {});\n" ++
        "(check.deepEqual)(items, {});\ncheck[\"deepEqual\"](items, {});\n" ++
        "check[`deepEqual`](items, {});\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a call with more than thirty two arguments checks the real argument count" {
    const middle = "configure(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, " ++
        "1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, {}, 1, 1);\n";

    const trailing = "configure(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, " ++
        "1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, {});\n";

    try testing.expect_quiet(@This(), .javascript, middle);
    try testing.expect_anchors(@This(), .javascript, trailing, &.{.{ 1, 110 }});
}

test "rust Default::default() and borrowed empty options report as arguments" {
    const source = "fn run() {\n    runv(Default::default());\n" ++
        "    two(1, Default::default());\n" ++
        "    runv(std::default::Default::default());\n" ++
        "    runv(&RenderOptions::default());\n" ++
        "    runv(&mut Default::default());\n" ++
        "    let held = Value::from(Default::default());\n" ++
        "    let _ = held;\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{
        .{ 2, 10 },
        .{ 3, 12 },
        .{ 4, 10 },
        .{ 5, 10 },
        .{ 6, 10 },
    });
}

test "go and odin pointers to empty options report while zig pointers stay quiet" {
    const go_source = "package p\n\nfunc f() {\n\trun(&Options{})\n\tcfg(&tls.Config{})\n" ++
        "\tdraw(&Point{})\n}\n";

    const odin_source = "package p\n\nf :: proc() {\n\trun(&Options{})\n\tcfg(&pkg.Options{})\n" ++
        "\tdraw(&Point{})\n}\n";

    const zig_source = "fn run() void {\n    take(&.{});\n    take(&Options{});\n}\n";

    try testing.expect_anchors(@This(), .go, go_source, &.{ .{ 4, 6 }, .{ 5, 6 } });
    try testing.expect_anchors(@This(), .odin, odin_source, &.{ .{ 4, 6 }, .{ 5, 6 } });
    try testing.expect_quiet(@This(), .zig, zig_source);
}

test "typescript empty object behind parens, as, satisfies, or angle assertion reports" {
    const source = "interface Options { debug?: boolean }\n" ++
        "declare function foo(a: string, o: Options): void;\n" ++
        "foo(\"a\", ({}));\nfoo(\"a\", {} as Options);\n" ++
        "foo(\"a\", {} satisfies Options);\nfoo(\"a\", <Options>{});\n" ++
        "foo(\"a\", ({} as Options)!);\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 3, 10 },
        .{ 4, 10 },
        .{ 5, 10 },
        .{ 6, 10 },
        .{ 7, 10 },
    });
}

test "python dict() without arguments matches {} when not rebound" {
    const firing = "def configure(url, options):\n    return (url, options)\n\n" ++
        "def run():\n    configure(\"u\", dict())\n    configure(\"u\", dict( ))\n";

    const quiet = "def configure(url, options):\n    return (url, options)\n\n" ++
        "def index(url, data):\n    return (url, data)\n\n" ++
        "def run(middleware, request, view, cache, key):\n" ++
        "    configure(\"u\", dict(timeout=5))\n" ++
        "    index(\"u\", dict())\n" ++
        "    middleware.process_view(request, view, (), dict())\n" ++
        "    cache.set(key, dict())\n" ++
        "    RequestContext(request, dict())\n";

    const rebound = "def dict():\n    return 1\n\ndef run():\n    configure(\"u\", dict())\n";

    try testing.expect_anchors(@This(), .python, firing, &.{ .{ 5, 20 }, .{ 6, 20 } });
    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_quiet(@This(), .python, rebound);
}

test "TIGER-1809 a quoted format name is read without its quotes" {
    const quiet = "fn f() void {\n    lib.log.@\"error\"(\"x\", .{});\n" ++
        "    lib.log.@\"warn\"(\"x\", .{});\n    lib.log.warn(\"x\", .{});\n}\n";

    const reported = "fn f() void {\n    lib.held.@\"start\"(\"x\", .{});\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);

    var findings = try testing.analyze(@This(), .zig, reported);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "TIGER-1812 an aliased std format call is not the namesake in the file" {
    const head = "const std = @import(\"std\");\nconst debug = std.debug;\n" ++
        "const log = std.log.scoped(.tool);\n\nconst Options = struct {\n" ++
        "    wide: bool = false,\n};\n\n" ++
        "fn print(text: []const u8, options: Options) void {\n    use(text, options);\n}\n\n" ++
        "const Parser = struct {\n" ++
        "    fn info(self: *Parser, text: []const u8, options: Options) void {\n" ++
        "        use(self, text, options);\n    }\n};\n\n";

    const quiet = head ++ "fn f() void {\n    debug.print(\"x\", .{});\n" ++
        "    std.debug.print(\"y\", .{});\n    @import(\"std\").debug.print(\"z\", .{});\n" ++
        "    log.info(\"x\", .{});\n}\n";

    const reported = head ++ "fn f(parser: *Parser) void {\n    print(\"x\", .{});\n" ++
        "    parser.info(\"x\", .{});\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);

    var findings = try testing.analyze(@This(), .zig, reported);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
}
