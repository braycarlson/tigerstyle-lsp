const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const value_targets = @import("../value_targets.zig");
const Context = @import("../context.zig");
const Function = scylla.View.Function;
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"There's a sharp discontinuity between a function fitting on a screen, " ++
                "and having to scroll to see how long it is. For this physical reason we " ++
                "enforce a hard limit of 70 lines per function.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 4: \"No function should be longer than what can be printed " ++
                "on a single sheet of paper in a standard reference format with one line per " ++
                "statement and one line per declaration. Typically, this means no more than " ++
                "about 60 lines of code per function.\"",
        },
    },
    .code = "TS002",
    .default_on = true,
    .description = "A function fits in 70 lines, so that one screen holds the whole unit of work.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "function-too-long",
    .severity = .warning,
    .summary = "A function must fit within `function_lines_max`",
    .url = "",
};

const function_trail_max: u32 = 1 << 10;
const generic_tokens_max: u32 = 256;
const macro_header_tokens_max: u32 = 256;
const parenthesized_depth_max: u32 = 16;
const test_calls = [_][]const u8{ "bench", "describe", "it", "test" };

pub fn run(context: *const Context, sink: *Sink) void {
    var functions = context.views(.function);

    assert(functions.remaining <= context.front.node_count());

    for (0..functions.remaining) |_| {
        const node = functions.next() orelse break;
        if (is_a_test(node)) continue;

        if (is_function_expression(node)) {
            if (!should_measure_expression(context, node)) continue;
        }

        measure(context, sink, node);
    }

    var lambdas = context.views(.lambda);

    assert(lambdas.remaining <= context.front.node_count());

    for (0..lambdas.remaining) |_| {
        const node = lambdas.next() orelse break;
        if (!should_measure_expression(context, node)) continue;

        measure(context, sink, node);
    }

    if (context.front.language == .rust) measure_rust_macro_functions(context, sink);
}

fn measure(context: *const Context, sink: *Sink, node: View) void {
    assert(node.index() < context.front.node_count());

    const allowed = context.settings.thresholds.function_lines_max;
    const function = node.as_function() orelse return;
    if (returns_a_namespace(context, function)) return;

    const header = header_offset_of(context, node);
    const end = trailing_end_of(context, node, header);

    assert(end >= header);

    const lines = context.lines_of(.between(.{ .start = header, .stop = end }));

    assert(lines >= 1);

    if (lines <= allowed) return;

    sink.report_formatted(
        opening_marker_of(context, node),
        "the function is {d} lines, over the {d} line limit",
        .{ lines, allowed },
    );
}

fn is_a_test(node: View) bool {
    assert(node.index() < node.node_count());
    assert(node.category() == .function);

    return switch (node) {
        .zig => |held| held.kind() == .test_decl,
        .go, .javascript, .odin, .python, .rust => false,
    };
}

fn is_function_expression(node: View) bool {
    assert(node.index() < node.node_count());

    const expression = switch (node) {
        .javascript => |held| held.kind() == .function_expression or
            held.kind() == .generator_function,
        .go, .odin, .python, .rust, .zig => false,
    };

    if (expression) assert(node.category() == .function);

    return expression;
}

fn should_measure_expression(context: *const Context, node: View) bool {
    assert(node.index() < context.front.node_count());
    assert(node.category() == .lambda or is_function_expression(node));

    if (bound_name_of(context, node) != null) return true;
    if (is_default_export_function(node)) return true;
    if (is_test_callback(context, node)) return false;
    if (is_named_function_expression(node)) return true;
    return is_call_or_invoked_lambda(node);
}

fn is_default_export_function(node: View) bool {
    assert(node.index() < node.node_count());

    if (node != .javascript) return false;

    switch (node.javascript.kind()) {
        .arrow_function,
        .function_expression,
        .generator_function,
        => {},
        else => return false,
    }

    const unwrapped = unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return false;

    assert(parent.index() < unwrapped.index());

    return parent.javascript.kind() == .export_statement;
}

fn is_call_or_invoked_lambda(node: View) bool {
    assert(node.index() < node.node_count());

    const unwrapped = unwrap_bound_expression(node);
    const parent = unwrapped.parent() orelse return false;

    assert(parent.index() < unwrapped.index());

    if (parent.category() == .call) return true;

    return switch (parent) {
        .javascript => |held| blk: {
            if (held.kind() == .template_substitution) break :blk fills_a_tagged_template(parent);
            if (held.kind() != .arguments) break :blk false;

            const call = parent.parent() orelse break :blk false;
            const kind = call.javascript.kind();

            break :blk kind == .call_expression or kind == .new_expression;
        },
        .python => |held| blk: {
            if (held.kind() != .keyword) break :blk false;

            const call = parent.parent() orelse break :blk false;

            break :blk call.category() == .call;
        },
        .odin => |held| blk: {
            if (held.kind() != .field) break :blk false;

            const call = parent.parent() orelse break :blk false;

            break :blk call.category() == .call;
        },
        .go, .rust, .zig => false,
    };
}

fn fills_a_tagged_template(substitution: View) bool {
    assert(substitution == .javascript);
    assert(substitution.javascript.kind() == .template_substitution);

    const template = substitution.parent() orelse return false;
    const call = template.parent() orelse return false;
    if (call.javascript.kind() != .call_expression) return false;

    return !same_first_child(&.{ .child = template, .parent = call });
}

fn is_named_function_expression(node: View) bool {
    assert(node.index() < node.node_count());
    assert(node.span().offset <= node.span().end());

    if (!is_function_expression(node)) return false;

    const function = node.as_function() orelse return false;

    return function.name_token() != null;
}

fn is_test_callback(context: *const Context, node: View) bool {
    assert(node.index() < context.front.node_count());

    if (node != .javascript) return false;

    const unwrapped = unwrap_bound_expression(node);
    const arguments = unwrapped.parent() orelse return false;
    if (arguments.javascript.kind() != .arguments) return false;

    const call = arguments.parent() orelse return false;
    if (call.javascript.kind() != .call_expression) return false;

    const callee = call.child_first() orelse return false;
    const head = identifier_head(context.span_text(callee.span()));

    if (scan.word_in(&test_calls, head)) return true;

    if (callee.javascript.as_member()) |member| {
        const property = member.property() orelse return false;

        return scan.word_in(&test_calls, property.text(context.source));
    }

    return false;
}

fn identifier_head(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    for (text, 0..) |byte, index| {
        if (scan.is_identifier_part(byte)) continue;

        assert(index < text.len);

        return text[0..index];
    }

    return text;
}

fn bound_name_of(context: *const Context, view: View) ?u32 {
    assert(view.index() < view.node_count());

    if (view.category() != .lambda) {
        if (!is_function_expression(view)) {
            const function = view.as_function() orelse return null;

            return function.name_token();
        }
    }

    const unwrapped = unwrap_bound_expression(view);
    const parent = unwrapped.parent() orelse return null;
    const offset = unwrapped.span().offset;

    assert(unwrapped.index() <= view.index());
    assert(parent.index() < unwrapped.index());

    return switch (parent.category()) {
        .declaration => declared_name_of(&.{ .parent = parent, .view = unwrapped }, offset),
        .assignment => assigned_name_of(
            context,
            &.{ .parent = parent, .view = unwrapped },
            offset,
        ),
        .expression => keyed_name_of(.{ .parent = parent, .view = unwrapped }),
        .parameter => parameter_default_name_of(&.{ .parent = parent, .view = unwrapped }),
        else => null,
    };
}

fn unwrap_bound_expression(view: View) View {
    assert(view.index() < view.node_count());

    var current = view;

    for (0..parenthesized_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (!is_transparent_wrapper(&.{ .child = current, .parent = parent })) break;

        current = parent;
    }

    assert(current.index() <= view.index());

    return current;
}

fn is_transparent_wrapper(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.parent.index() < options.parent.node_count());

    if (is_parenthesized(options.parent)) return true;
    if (options.parent != .javascript) return false;

    return switch (options.parent.javascript.kind()) {
        .as_expression, .non_null_expression, .satisfies_expression => same_first_child(&.{
            .child = options.child,
            .parent = options.parent,
        }),
        .type_assertion => same_last_child(&.{ .child = options.child, .parent = options.parent }),
        else => false,
    };
}

fn same_first_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());

    const first = options.parent.child_first() orelse return false;

    assert(first.index() > options.parent.index());

    return first.index() == options.child.index();
}

fn same_last_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());

    const last = options.parent.children().last() orelse return false;

    assert(last.index() > options.parent.index());

    return last.index() == options.child.index();
}

fn is_parenthesized(view: View) bool {
    assert(view.index() < view.node_count());

    const grouped = switch (view) {
        .go => |held| held.kind() == .paren_expr,
        .javascript => |held| held.kind() == .parenthesized_expression,
        .odin => |held| held.kind() == .parenthesized_expression,
        .python => |held| held.kind() == .parenthesized,
        .rust => |held| held.kind() == .expr_paren or held.kind() == .expr_group,
        .zig => |held| held.kind() == .grouped_expression,
    };

    if (grouped) assert(view.category() == .expression);

    return grouped;
}

fn declared_name_of(options: *const struct { parent: View, view: View }, offset: u32) ?u32 {
    assert(offset <= options.parent.span().end());
    assert(options.parent.category() == .declaration);
    assert(options.parent.span().offset <= options.view.span().offset);

    if (options.parent == .javascript) {
        if (options.parent.as_field()) |field| {
            const value = field.value() orelse return null;
            if (!std.meta.eql(value.span(), options.view.span())) return null;
            return field.name_token();
        }
    }

    if (options.parent.as_declaration()) |declaration| {
        var names = declaration.names();
        if (names.next()) |position| return position;
    }

    return name_before(options.parent, offset);
}

fn assigned_name_of(
    context: *const Context,
    options: *const struct { parent: View, view: View },
    offset: u32,
) ?u32 {
    assert(options.parent.category() == .assignment);
    assert(offset <= options.parent.span().end());
    assert(options.parent.span().offset <= options.view.span().offset);

    if (updates_in_place(options.parent)) return null;

    if (value_targets.holds_a_list(options.parent)) {
        return value_targets.variable_of(
            context,
            &.{ .parent = options.parent, .value = options.view },
        );
    }

    if (options.parent == .javascript) {
        if (options.parent.javascript.kind() != .assignment_expression) return null;

        var children = options.parent.children();
        const target = children.next() orelse return null;
        const value = children.next() orelse return null;

        assert(target.index() < value.index());

        if (!std.meta.eql(value.span(), options.view.span())) return null;
        return token_first_of(target);
    }

    return name_before(options.parent, offset);
}

fn keyed_name_of(options: struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .expression);
    assert(options.parent.index() < options.view.index());

    if (options.parent == .python) return null;

    var children = options.parent.children();
    const key = children.next() orelse return null;
    const value = children.next() orelse return null;

    assert(key.index() < value.index());

    if (!std.meta.eql(value.span(), options.view.span())) return null;

    if (options.parent == .javascript) {
        return switch (options.parent.javascript.kind()) {
            .assignment_pattern, .pair => token_first_of(key),
            else => null,
        };
    }

    if (key.category() != .name) return null;
    if (!is_keyed(&.{ .key = key, .value = value })) return null;

    var positions = key.positions();

    return positions.next();
}

fn parameter_default_name_of(options: *const struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .parameter);
    assert(options.parent.index() < options.view.index());

    if (options.parent != .javascript) return null;

    const kind = options.parent.javascript.kind();

    if (kind != .required_parameter) {
        if (kind != .optional_parameter) return null;
    }

    const equal = options.parent.javascript.token_first(.equal) orelse return null;
    if (options.view.token_start() <= equal) return null;

    var children = options.parent.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.javascript.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            else => return token_first_of(child),
        }
    }

    return null;
}

fn token_first_of(view: View) ?u32 {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    for (view.token_start()..view.token_end()) |position| {
        const index: u32 = @intCast(position);
        if (view.token_at(index).kind != .comment) return index;
    }

    return null;
}

fn updates_in_place(assignment: View) bool {
    assert(assignment.category() == .assignment);
    assert(assignment.index() < assignment.node_count());

    return switch (assignment) {
        .python => |held| held.kind() == .aug_assign,
        else => false,
    };
}

fn is_keyed(options: *const struct { key: View, value: View }) bool {
    assert(options.key.category() == .name);
    assert(options.key.token_end() <= options.value.token_start());

    for (options.key.token_end()..options.value.token_start()) |position| {
        const token = options.key.token_at(@intCast(position));
        if (token.is_punctuation(.assign)) return true;
        if (token.is_punctuation(.colon)) return true;
    }

    return false;
}

fn name_before(parent: View, offset: u32) ?u32 {
    assert(parent.index() < parent.node_count());

    var names = parent.children_of(.name);

    for (0..names.remaining) |_| {
        const name = names.next() orelse return null;

        assert(name.category() == .name);
        assert(name.index() > parent.index());

        if (name.span().end() > offset) continue;

        var positions = name.positions();

        return positions.next();
    }

    return null;
}

fn returns_a_namespace(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (!context.conventions.types_are_values) return false;

    const span = function.returns_span() orelse return false;

    assert(span.end() <= context.source.len);

    const spelled = scan.trim_ascii(context.span_text(span));

    assert(spelled.len <= span.length);

    return std.mem.eql(u8, spelled, shape.type_word);
}

fn header_offset_of(context: *const Context, node: View) u32 {
    assert(node.span().end() <= context.source.len);

    const anchor = anchor_of(context, node) orelse return node.span().offset;
    const start = context.line_span(context.line_of(anchor)).offset;

    assert(start <= anchor);
    assert(anchor <= context.source.len);

    return start;
}

fn anchor_of(context: *const Context, node: View) ?u32 {
    assert(node.span().end() <= context.source.len);

    if (support.follows_a_value(context, node)) return node.span().offset;
    if (bound_name_of(context, node)) |name| return context.front_token(name).offset;

    if (is_default_export_function(node)) {
        const parent = unwrap_bound_expression(node).parent().?;

        return parent.span().offset;
    }

    const function = node.as_function() orelse return null;
    const parameters = function.parameters_span() orelse return null;

    assert(parameters.end() <= context.source.len);
    assert(parameters.length > 0);

    return parameters.offset;
}

fn trailing_end_of(context: *const Context, node: View, header: u32) u32 {
    assert(node.span().end() <= context.source.len);
    assert(header <= context.source.len);

    const span = node.span();
    if (context.front.language != .python) return span.end();

    const opens = indent_of(context, header);
    var line = context.line_of(span.end());
    var end = span.end();

    for (0..function_trail_max) |_| {
        const next = line + 1;
        if (next >= context.line_count()) break;

        const held = context.line_span(next);

        if (scan.trim_ascii(context.span_text(held)).len > 0) {
            if (indent_of(context, held.offset) <= opens) break;

            end = held.end();
        }

        line = next;
    }

    assert(end >= span.end());
    assert(line < context.line_count());

    return end;
}

fn indent_of(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    const span = context.line_span(context.line_of(offset));
    const leading = leading_of(context.span_text(span));

    assert(leading <= span.length);

    return leading;
}

fn opening_marker_of(context: *const Context, node: View) Span {
    assert(node.span().end() <= context.source.len);

    const span = context.line_span(context.line_of(header_offset_of(context, node)));
    const leading = leading_of(context.span_text(span));

    assert(leading <= span.length);
    assert(span.end() <= context.source.len);

    return character_at(context, span.offset + leading);
}

fn character_at(context: *const Context, offset: u32) Span {
    assert(offset < context.source.len);

    const byte = context.source[offset];

    const length: u32 = std.unicode.utf8ByteSequenceLength(byte) catch |failure| switch (failure) {
        error.Utf8InvalidStartByte => 1,
    };

    const remaining: u32 = @intCast(context.source.len - offset);

    assert(length >= 1);
    assert(length <= 4);

    return .{ .offset = offset, .length = @min(length, remaining) };
}

fn leading_of(text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = std.mem.trimStart(u8, text, scan.ascii_whitespace);

    assert(trimmed.len <= text.len);
    if (trimmed.len > 0) assert(!scan.is_ascii_whitespace(trimmed[0]));

    const leading: u32 = @intCast(text.len - trimmed.len);

    if (leading > 0) assert(scan.is_ascii_whitespace(text[leading - 1]));

    return leading;
}

fn measure_rust_macro_functions(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .rust);

    var calls = context.views(.call);
    var covered_end: u32 = 0;

    assert(calls.remaining <= context.front.node_count());

    for (0..calls.remaining) |_| {
        const node = calls.next() orelse break;

        switch (node.rust.kind()) {
            .foreign_item_macro,
            .impl_item_macro,
            .item_macro,
            .stmt_macro,
            .trait_item_macro,
            => {},
            else => continue,
        }

        const span = node.span();
        if (span.offset < covered_end) continue;

        covered_end = span.end();
        scan_rust_macro_node(context, sink, span);
    }
}

fn scan_rust_macro_node(context: *const Context, sink: *Sink, span: Span) void {
    assert(context.front.language == .rust);
    assert(span.end() <= context.source.len);

    const start = context.lexer_index_from(span.offset);
    const stop = context.lexer_index_from(span.end());
    if (start >= stop) return;

    const tokens = context.tokens;
    const is_macro_rules = std.mem.eql(u8, context.text(tokens[start]), "macro_rules");
    var bang: ?u32 = null;

    for (start..stop) |position| {
        if (tokens[position].is_punctuation(.bang)) {
            bang = @intCast(position);

            break;
        }
    }

    const after_bang = (bang orelse return) + 1;
    const open = find_macro_body_open(context, .{ .from = after_bang, .until = stop }) orelse
        return;

    const close = context.pairs.partner_of(open) orelse return;
    if (close >= stop) return;

    assert(open < close);

    if (is_macro_rules) {
        scan_macro_rules_transcribers(context, sink, .{ .open = open, .close = close });
    } else {
        scan_rust_macro_tokens(context, sink, .{ .start = open + 1, .stop = close });
    }
}

fn find_macro_body_open(
    context: *const Context,
    range: struct { from: u32, until: u32 },
) ?u32 {
    assert(range.from <= range.until);
    assert(range.until <= context.tokens.len);

    var cursor = range.from;

    for (0..4) |_| {
        const next = context.significant_from_hint(.{
            .hint = cursor,
            .offset = if (cursor < context.tokens.len)
                context.tokens[cursor].offset
            else
                @intCast(context.source.len),
        }) orelse return null;

        if (next >= range.until) return null;
        if (context.tokens[next].opens_a_group_or_block()) return next;
        if (context.tokens[next].kind != .identifier) return null;

        cursor = next + 1;
    }

    return null;
}

fn scan_macro_rules_transcribers(
    context: *const Context,
    sink: *Sink,
    range: struct { close: u32, open: u32 },
) void {
    assert(range.open < range.close);
    assert(range.close < context.tokens.len);

    const tokens = context.tokens;
    var cursor = range.open + 1;

    for (0..range.close - range.open) |_| {
        if (cursor >= range.close) break;

        const token = tokens[cursor];

        if (token.opens_a_group_or_block()) {
            const partner = context.pairs.partner_of(cursor) orelse break;
            if (partner >= range.close) break;

            cursor = partner + 1;

            continue;
        }

        if (std.mem.eql(u8, context.text(token), "=>")) {
            const next = next_significant_before(tokens, .{
                .from = cursor + 1,
                .stop = range.close,
            }) orelse break;

            if (tokens[next].opens_a_group_or_block()) {
                const body_close = context.pairs.partner_of(next) orelse break;
                if (body_close >= range.close) break;

                scan_rust_macro_tokens(context, sink, .{ .start = next + 1, .stop = body_close });
                cursor = body_close + 1;

                continue;
            }
        }

        cursor += 1;
    }
}

fn scan_rust_macro_tokens(
    context: *const Context,
    sink: *Sink,
    range: struct { start: u32, stop: u32 },
) void {
    assert(range.start <= range.stop);
    assert(range.stop <= context.tokens.len);

    const allowed = context.settings.thresholds.function_lines_max;
    const tokens = context.tokens;

    for (range.start..range.stop) |position| {
        const index: u32 = @intCast(position);
        if (!tokens[index].is_keyword(.function)) continue;

        const close = rust_macro_fn_body_end(context, .{
            .fn_index = index,
            .stop = range.stop,
        }) orelse continue;

        const header_line = context.line_of(tokens[index].offset);
        const header_span = context.line_span(header_line);
        const end = tokens[close].end();

        assert(end >= header_span.offset);

        const lines = context.lines_of(.between(.{ .start = header_span.offset, .stop = end }));
        if (lines <= allowed) continue;

        const leading = leading_of(context.span_text(header_span));

        sink.report_formatted(
            character_at(context, header_span.offset + leading),
            "the function is {d} lines, over the {d} line limit",
            .{ lines, allowed },
        );
    }
}

fn rust_macro_fn_body_end(
    context: *const Context,
    bounds: struct { fn_index: u32, stop: u32 },
) ?u32 {
    assert(bounds.fn_index < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;

    const name_first = next_significant_before(tokens, .{
        .from = bounds.fn_index + 1,
        .stop = bounds.stop,
    }) orelse return null;

    const after_name = rust_macro_fn_after_name(context, .{
        .name_first = name_first,
        .stop = bounds.stop,
    }) orelse return null;

    const paren_open = rust_skip_generics(context, .{
        .start = after_name,
        .stop = bounds.stop,
    }) orelse return null;

    if (!tokens[paren_open].is_punctuation(.paren_open)) return null;

    const paren_close = context.pairs.partner_of(paren_open) orelse return null;
    if (paren_close >= bounds.stop) return null;

    return rust_find_fn_body_close(context, .{ .start = paren_close + 1, .stop = bounds.stop });
}

fn rust_macro_fn_after_name(
    context: *const Context,
    bounds: struct { name_first: u32, stop: u32 },
) ?u32 {
    assert(bounds.name_first < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;
    const token = tokens[bounds.name_first];

    if (token.kind == .identifier) {
        return next_significant_before(tokens, .{
            .from = bounds.name_first + 1,
            .stop = bounds.stop,
        });
    }

    if (!std.mem.eql(u8, context.text(token), "$")) return null;

    const ident = next_significant_before(tokens, .{
        .from = bounds.name_first + 1,
        .stop = bounds.stop,
    }) orelse return null;

    if (tokens[ident].kind != .identifier) return null;

    return next_significant_before(tokens, .{ .from = ident + 1, .stop = bounds.stop });
}

fn rust_skip_generics(context: *const Context, bounds: struct { start: u32, stop: u32 }) ?u32 {
    assert(bounds.start < bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;
    if (!tokens[bounds.start].is_punctuation(.less)) return bounds.start;

    var depth: u32 = 0;
    var cursor = bounds.start;

    for (0..generic_tokens_max) |_| {
        if (cursor >= bounds.stop) return null;

        const token = tokens[cursor];
        const ends_signature = token.is_punctuation(.semicolon) or token.kind == .block_start;

        if (token.is_punctuation(.less)) {
            depth += 1;
        } else if (token.is_punctuation(.greater)) {
            depth -|= 1;

            if (depth == 0) return next_significant_before(tokens, .{
                .from = cursor + 1,
                .stop = bounds.stop,
            });
        } else if (ends_signature) {
            return null;
        } else {}

        cursor += 1;
    }

    return null;
}

fn rust_find_fn_body_close(context: *const Context, bounds: struct { start: u32, stop: u32 }) ?u32 {
    assert(bounds.start <= bounds.stop);
    assert(bounds.stop <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = bounds.start;
    var angle_depth: u32 = 0;

    for (0..macro_header_tokens_max) |_| {
        if (cursor >= bounds.stop) return null;

        const token = tokens[cursor];

        if (token.kind == .block_start) {
            if (angle_depth == 0) {
                const close = context.pairs.partner_of(cursor) orelse return null;
                if (close >= bounds.stop) return null;
                return close;
            }
        }

        if (token.opens_a_group()) {
            const partner = context.pairs.partner_of(cursor) orelse return null;
            if (partner >= bounds.stop) return null;

            cursor = partner + 1;

            continue;
        }

        const ends_header = angle_depth == 0 and (token.is_punctuation(.semicolon) or
            token.kind == .block_end);

        if (token.is_punctuation(.less)) {
            angle_depth += 1;
        } else if (token.is_punctuation(.greater)) {
            angle_depth -|= 1;
        } else if (ends_header) {
            return null;
        } else {}

        cursor += 1;
    }

    return null;
}

fn next_significant_before(tokens: []const Token, bounds: struct { from: u32, stop: u32 }) ?u32 {
    assert(bounds.from <= bounds.stop);
    assert(bounds.stop <= tokens.len);

    for (bounds.from..bounds.stop) |position| {
        if (Token.is_significant(tokens[position].kind)) return @intCast(position);
    }

    return null;
}

fn repeated(
    gpa: std.mem.Allocator,
    options: *const struct { closing: []const u8, line: []const u8, opening: []const u8 },
) ![]u8 {
    assert(options.line.len > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, options.opening);

    for (0..80) |_| try source.appendSlice(gpa, options.line);

    try source.appendSlice(gpa, options.closing);

    return source.toOwnedSlice(gpa);
}

fn paired_literals(
    gpa: std.mem.Allocator,
    options: *const struct {
        closing: []const u8 = "}\n",
        line_count_second: u32,
        middle: []const u8,
        opening: []const u8,
    },
) ![]u8 {
    assert(options.line_count_second > 0);
    assert(options.opening.len > options.middle.len);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, options.opening);

    for (0..40) |_| try source.appendSlice(gpa, "    step()\n");

    try source.appendSlice(gpa, options.middle);

    for (0..options.line_count_second) |_| try source.appendSlice(gpa, "    step()\n");

    try source.appendSlice(gpa, options.closing);

    return source.toOwnedSlice(gpa);
}

fn python_function_of(gpa: std.mem.Allocator, body: u32, trailer: []const u8) ![]u8 {
    assert(body > 0);

    if (trailer.len > 0) assert(trailer[trailer.len - 1] == '\n');

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "def wide():\n");

    for (0..body) |index| try source.print(gpa, "    value{d} = {d}\n", .{ index, index });

    try source.appendSlice(gpa, trailer);

    return source.toOwnedSlice(gpa);
}

test "a long function is reported once" {
    const gpa = std.testing.allocator;

    const source = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    let value = 1;\n",
        .opening = "fn wide() {\n",
    });

    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "82 lines") != null);
}

test "a trailing sibling comment is not part of the function" {
    const gpa = std.testing.allocator;
    const bare = try python_function_of(gpa, 69, "");
    defer gpa.free(bare);

    const commented = try python_function_of(gpa, 69, "# a note about what follows\n");
    defer gpa.free(commented);

    try testing.expect_quiet(@This(), .python, bare);
    try testing.expect_quiet(@This(), .python, commented);
}

test "a trailing comment inside the body is part of the function" {
    const gpa = std.testing.allocator;
    const inside = try python_function_of(gpa, 70, "    # a note about the line above\n");
    defer gpa.free(inside);

    var findings = try testing.analyze(@This(), .python, inside);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "72 lines") != null);
}

test "a trailing sibling comment counts the same as a dedented statement" {
    const gpa = std.testing.allocator;
    const commented = try python_function_of(gpa, 70, "# a note\n");
    defer gpa.free(commented);

    const statement = try python_function_of(gpa, 70, "value = 1\n");
    defer gpa.free(statement);

    var commented_findings = try testing.analyze(@This(), .python, commented);
    defer commented_findings.deinit();

    var statement_findings = try testing.analyze(@This(), .python, statement);
    defer statement_findings.deinit();

    try std.testing.expectEqual(commented_findings.count(), statement_findings.count());

    for (0..commented_findings.count()) |index| {
        const expected = commented_findings.message(@intCast(index));

        try std.testing.expectEqualStrings(expected, statement_findings.message(@intCast(index)));
    }
}

test "a short function is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn narrow() {\n    let value = 1;\n}\n");
}

test "a long arrow function bound to a name is reported" {
    const gpa = std.testing.allocator;

    const source = try repeated(gpa, &.{
        .closing = "};\n",
        .line = "    const value = 1;\n",
        .opening = "const wide = () => {\n",
    });

    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a long arrow function passed as an argument is measured unless it is a test callback" {
    const gpa = std.testing.allocator;

    const source = try repeated(gpa, &.{
        .closing = "});\n",
        .line = "    const value = 1;\n",
        .opening = "run(() => {\n",
    });

    defer gpa.free(source);

    const test_block = try repeated(gpa, &.{
        .closing = "});\n",
        .line = "    const value = 1;\n",
        .opening = "describe(\"suite\", () => {\n",
    });

    defer gpa.free(test_block);

    const it_only = try repeated(gpa, &.{
        .closing = "});\n",
        .line = "    const value = 1;\n",
        .opening = "it.only(\"case\", function () {\n",
    });

    defer gpa.free(it_only);

    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try testing.expect_quiet(@This(), .javascript, test_block);
    try testing.expect_quiet(@This(), .javascript, it_only);
}

test "a long zig test block is quiet" {
    const gpa = std.testing.allocator;

    const named = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    _ = 1;\n",
        .opening = "test \"wide\" {\n",
    });

    defer gpa.free(named);

    const anonymous = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    _ = 1;\n",
        .opening = "test {\n",
    });

    defer gpa.free(anonymous);

    const function = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    _ = 1;\n",
        .opening = "fn wide() void {\n",
    });

    defer gpa.free(function);

    try testing.expect_quiet(@This(), .zig, named);
    try testing.expect_quiet(@This(), .zig, anonymous);

    var findings = try testing.analyze(@This(), .zig, function);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a long python lambda in parentheses is bound and a dictionary value is not" {
    const gpa = std.testing.allocator;

    const bound = try repeated(gpa, &.{
        .closing = "    )\n)\n",
        .line = "        + 1\n",
        .opening = "wide = (\n    lambda a: (\n        a\n",
    });

    defer gpa.free(bound);

    const mapped = try repeated(gpa, &.{
        .closing = "    )\n}\n",
        .line = "        + 1\n",
        .opening = "table = {\n    handler: lambda a: (\n        a\n",
    });

    defer gpa.free(mapped);

    var findings = try testing.analyze(@This(), .python, bound);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try testing.expect_quiet(@This(), .python, mapped);
}

test "unbound javascript function expressions measure call arguments and iifes" {
    const gpa = std.testing.allocator;

    const passed = try repeated(gpa, &.{
        .closing = "});\n",
        .line = "    a();\n",
        .opening = "run(function () {\n",
    });

    defer gpa.free(passed);

    const iife = try repeated(gpa, &.{
        .closing = "})();\n",
        .line = "    a();\n",
        .opening = "(function () {\n",
    });

    defer gpa.free(iife);

    const returned = try repeated(gpa, &.{
        .closing = "    };\n}\n",
        .line = "        a();\n",
        .opening = "function make() {\n    return function () {\n",
    });

    defer gpa.free(returned);

    const bound = try repeated(gpa, &.{
        .closing = "    };\n",
        .line = "        a();\n",
        .opening = "const f =\n    function () {\n",
    });

    defer gpa.free(bound);

    var passed_findings = try testing.analyze(@This(), .javascript, passed);
    defer passed_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), passed_findings.count());

    var iife_findings = try testing.analyze(@This(), .javascript, iife);
    defer iife_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), iife_findings.count());

    var returned_findings = try testing.analyze(@This(), .javascript, returned);
    defer returned_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), returned_findings.count());
    try std.testing.expectEqual(@as(u32, 0), returned_findings.span(0).offset);

    var bound_findings = try testing.analyze(@This(), .javascript, bound);
    defer bound_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), bound_findings.count());
    try std.testing.expectEqual(@as(u32, 0), bound_findings.span(0).offset);
    try std.testing.expect(std.mem.find(u8, bound_findings.message(0), "83 lines") != null);
}

test "javascript arrows assigned to members and indexes are measured" {
    const gpa = std.testing.allocator;

    const member = try repeated(gpa, &.{
        .closing = "};\n",
        .line = "    a();\n",
        .opening = "obj.f = () => {\n",
    });

    defer gpa.free(member);

    const indexed = try repeated(gpa, &.{
        .closing = "};\n",
        .line = "    a();\n",
        .opening = "backend[prop] = (...args) => {\n",
    });

    defer gpa.free(indexed);

    var member_findings = try testing.analyze(@This(), .javascript, member);
    defer member_findings.deinit();

    var indexed_findings = try testing.analyze(@This(), .javascript, indexed);
    defer indexed_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), member_findings.count());
    try std.testing.expectEqual(@as(u32, 1), indexed_findings.count());
}

test "javascript arrows under string keys, computed keys, and typescript defaults are measured" {
    const gpa = std.testing.allocator;

    const string_key = try repeated(gpa, &.{
        .closing = "    },\n};\n",
        .line = "        a();\n",
        .opening = "const o = {\n    'str': () => {\n",
    });

    defer gpa.free(string_key);

    const computed_key = try repeated(gpa, &.{
        .closing = "    },\n};\n",
        .line = "        a();\n",
        .opening = "const o = {\n    [k]: () => {\n",
    });

    defer gpa.free(computed_key);

    const ts_default = try repeated(gpa, &.{
        .closing = "    },\n) {}\n",
        .line = "        a();\n",
        .opening = "function make(\n    reduce = (items: number[]) => {\n",
    });

    defer gpa.free(ts_default);

    var string_findings = try testing.analyze(@This(), .javascript, string_key);
    defer string_findings.deinit();

    var computed_findings = try testing.analyze(@This(), .javascript, computed_key);
    defer computed_findings.deinit();

    var default_findings = try testing.analyze(@This(), .typescript, ts_default);
    defer default_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), string_findings.count());
    try std.testing.expectEqual(@as(u32, 1), computed_findings.count());
    try std.testing.expectEqual(@as(u32, 2), default_findings.count());
}

test "javascript functions do not absorb indented lines after their closing brace" {
    const gpa = std.testing.allocator;

    const trailed = try repeated(gpa, &.{
        .closing = "",
        .line = "    b();\n",
        .opening = "function f() { a(); }\n",
    });

    defer gpa.free(trailed);

    const signature = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    a();\n",
        .opening = "function f(o: { m(): void }) {\n",
    });

    defer gpa.free(signature);

    try testing.expect_quiet(@This(), .javascript, trailed);

    var signature_findings = try testing.analyze(@This(), .typescript, signature);
    defer signature_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), signature_findings.count());
    try std.testing.expect(std.mem.find(u8, signature_findings.message(0), "82 lines") != null);
}

test "anonymous export default functions and arrows are measured" {
    const gpa = std.testing.allocator;

    const plain = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    a();\n",
        .opening = "export default function () {\n",
    });

    defer gpa.free(plain);

    const async_fn = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    a();\n",
        .opening = "export default async function () {\n",
    });

    defer gpa.free(async_fn);

    const generator = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    yield 1;\n",
        .opening = "export default function* () {\n",
    });

    defer gpa.free(generator);

    const arrow = try repeated(gpa, &.{
        .closing = "};\n",
        .line = "    a();\n",
        .opening = "export default () => {\n",
    });

    defer gpa.free(arrow);

    for ([_][]const u8{ plain, async_fn, generator, arrow }) |source| {
        var js_findings = try testing.analyze(@This(), .javascript, source);
        defer js_findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), js_findings.count());
        try std.testing.expect(std.mem.find(u8, js_findings.message(0), "82 lines") != null);

        var ts_findings = try testing.analyze(@This(), .typescript, source);
        defer ts_findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), ts_findings.count());
    }
}

test "long go, rust, and odin callbacks passed straight to calls are measured" {
    const gpa = std.testing.allocator;

    const go_callback = try repeated(gpa, &.{
        .closing = "\t})\n}\n",
        .line = "\t\tstep()\n",
        .opening = "package p\n\nfunc outer() {\n\teventBox.Wait(func(e int) {\n",
    });

    defer gpa.free(go_callback);

    const rust_callback = try repeated(gpa, &.{
        .closing = "    });\n}\n",
        .line = "        step();\n",
        .opening = "fn outer() {\n    run(|x| {\n",
    });

    defer gpa.free(rust_callback);

    const odin_callback = try repeated(gpa, &.{
        .closing = "    })\n}\n",
        .line = "        step()\n",
        .opening = "package p\n\nouter :: proc() {\n    run(proc(x: int) {\n",
    });

    defer gpa.free(odin_callback);

    var go_findings = try testing.analyze(@This(), .go, go_callback);
    defer go_findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), go_findings.count());

    var rust_findings = try testing.analyze(@This(), .rust, rust_callback);
    defer rust_findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), rust_findings.count());

    var odin_findings = try testing.analyze(@This(), .odin, odin_callback);
    defer odin_findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), odin_findings.count());
}

test "TIGER-1345 each literal of a go or odin value list is measured from its own line" {
    const sources = [_]struct { Language, []const u8, []const u8 }{
        .{ .go, "package p\n\nvar first, second = func() {\n", "}, func() {\n" },
        .{ .odin, "package p\n\nfirst, second := proc() {\n", "}, proc() {\n" },
    };

    const gpa = std.testing.allocator;

    for (sources) |source| {
        const language, const opening, const middle = source;

        const quiet = try paired_literals(gpa, &.{
            .line_count_second = 40,
            .middle = middle,
            .opening = opening,
        });

        defer gpa.free(quiet);

        const reported = try paired_literals(gpa, &.{
            .line_count_second = 80,
            .middle = middle,
            .opening = opening,
        });

        defer gpa.free(reported);

        try testing.expect_quiet(@This(), language, quiet);
        try testing.expect_anchors(@This(), language, reported, &.{.{ 44, 1 }});
    }
}

test "TIGER-1345 the first literal of a go or odin value list is measured from its statement" {
    const gpa = std.testing.allocator;

    const go = try repeated(gpa, &.{
        .closing = "}, func() {}\n",
        .line = "    step()\n",
        .opening = "package p\n\nvar first, second =\n    func() {\n",
    });

    defer gpa.free(go);

    const odin = try repeated(gpa, &.{
        .closing = "}, proc() {}\n",
        .line = "    step()\n",
        .opening = "package p\n\nfirst, second :=\n    proc() {\n",
    });

    defer gpa.free(odin);

    try testing.expect_anchors(@This(), .go, go, &.{.{ 3, 1 }});
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 3, 1 }});
}

test "TIGER-1345 a literal that a go or odin list assigns is measured behind a plain target" {
    const go = "package p\n\nfunc f(held *runner) {\n";
    const odin = "package p\n\nf :: proc(held: ^Runner) {\n";
    const both = [_][2]u32{ .{ 3, 1 }, .{ 45, 1 } };

    const sources = [_]struct { Language, []const u8, []const u8, []const [2]u32 }{
        .{ .go, go ++ "held.run, first = func() {\n", "}, func() {\n", &both },
        .{ .go, go ++ "first, held.run = func() {\n", "}, func() {\n", both[0..1] },
        .{ .odin, odin ++ "held.run, first = proc() {\n", "}, proc() {\n", &both },
        .{ .odin, odin ++ "first, held.run = proc() {\n", "}, proc() {\n", both[0..1] },
    };

    const gpa = std.testing.allocator;

    for (sources) |source| {
        const language, const opening, const middle, const expected = source;

        const written = try paired_literals(gpa, &.{
            .closing = "}\n}\n",
            .line_count_second = 80,
            .middle = middle,
            .opening = opening,
        });

        defer gpa.free(written);

        try testing.expect_anchors(@This(), language, written, expected);
    }
}

test "rust functions inside macro_rules transcribers and item macro invocations are measured" {
    const gpa = std.testing.allocator;

    const transcriber = try repeated(gpa, &.{
        .closing = "        }\n    };\n}\n",
        .line = "            step();\n",
        .opening = "macro_rules! make {\n    () => {\n        fn generated() -> u32 {\n",
    });

    defer gpa.free(transcriber);

    const invocation = try repeated(gpa, &.{
        .closing = "    }\n}\n",
        .line = "        step();\n",
        .opening = "cfg_rt! {\n    fn inside_invocation() -> u32 {\n",
    });

    defer gpa.free(invocation);

    const short_macro = "macro_rules! make {\n    () => {\n        fn small() -> u32 {\n" ++
        "            1\n        }\n    };\n}\n\n" ++
        "cfg_rt! {\n    fn ok(cb: fn(u32) -> u32) -> u32 {\n        cb(1)\n    }\n}\n";

    var transcriber_findings = try testing.analyze(@This(), .rust, transcriber);
    defer transcriber_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), transcriber_findings.count());
    try std.testing.expect(std.mem.find(u8, transcriber_findings.message(0), "82 lines") != null);

    var invocation_findings = try testing.analyze(@This(), .rust, invocation);
    defer invocation_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), invocation_findings.count());
    try std.testing.expect(std.mem.find(u8, invocation_findings.message(0), "82 lines") != null);

    try testing.expect_quiet(@This(), .rust, short_macro);
}

test "a rust fn inside a macro is measured when the macro stands as an item or a statement" {
    const gpa = std.testing.allocator;

    const Macro = struct {
        anchors: []const [2]u32,
        closing: []const u8,
        opening: []const u8,
    };

    const macros = [_]Macro{
        .{
            .anchors = &.{},
            .closing = "    }\n};\n",
            .opening = "const TEXT: &str = tokens! {\n    fn bound() {\n",
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .closing = "    }}.len()\n}\n",
            .opening = "fn f() -> usize {\n    tokens! { fn received() {\n",
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .closing = "    }});\n}\n",
            .opening = "fn f() {\n    show(tokens! { fn passed() {\n",
        },
        .{
            .anchors = &.{ .{ 1, 1 }, .{ 3, 9 } },
            .closing = "        }\n    }\n\n    held();\n}\n",
            .opening = "fn f() {\n    keep! {\n        fn held() {\n",
        },
        .{
            .anchors = &.{ .{ 1, 1 }, .{ 3, 9 } },
            .closing = "        }\n    );\n}\n",
            .opening = "fn f() {\n    keep!(\n        fn held() {\n",
        },
        .{
            .anchors = &.{ .{ 1, 1 }, .{ 3, 9 } },
            .closing = "        }\n        3\n    }\n}\n",
            .opening = "fn f() -> u32 {\n    keep! {\n        fn held() {\n",
        },
    };

    for (&macros) |*macro| {
        const source = try repeated(gpa, &.{
            .closing = macro.closing,
            .line = "            step();\n",
            .opening = macro.opening,
        });

        defer gpa.free(source);
        errdefer std.debug.print("{s}\n", .{macro.opening});

        try testing.expect_anchors(@This(), .rust, source, macro.anchors);
    }
}

test "javascript member test callbacks like QUnit.test are exempt" {
    const gpa = std.testing.allocator;

    const qunit = try repeated(gpa, &.{
        .closing = "});\n",
        .line = "    assert.equal(1, 1);\n",
        .opening = "QUnit.test(\"init\", function (assert) {\n",
    });

    defer gpa.free(qunit);

    const non_test = try repeated(gpa, &.{
        .closing = "});\n",
        .line = "    step();\n",
        .opening = "runner.run(\"init\", function () {\n",
    });

    defer gpa.free(non_test);

    try testing.expect_quiet(@This(), .javascript, qunit);

    var findings = try testing.analyze(@This(), .javascript, non_test);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "TIGER-1899 a function whose name starts beyond ascii marks its whole first character" {
    const gpa = std.testing.allocator;

    const source = try repeated(gpa, &.{
        .closing = "}\n",
        .line = "    work()\n",
        .opening = "package p\n\n\u{c9}t\u{e9} :: proc() {\n",
    });

    defer gpa.free(source);

    try testing.expect_spans(@This(), .odin, source, &.{.{ 11, 13 }});
}

test {
    _ = @import("function_too_long_test.zig");
}
