const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const types = @import("../types.zig");
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;

const GoStarChain = struct {
    innermost: GoView,
    layers: u32,
};

const TokenRun = struct {
    end: u32,
    start: u32,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 9: \"The use of pointers should be restricted. Specifically, " ++
                "no more than one level of dereferencing is allowed.\"",
        },
    },
    .code = "TS051",
    .default_on = false,
    .description = "A pointer points at a value rather than at another pointer, so every access " ++
        "is one dereference a reader can follow.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "pointer-depth",
    .severity = .warning,
    .summary = "A pointer must not point at a pointer",
    .url = "",
};

const caret_sigil = "^";
const dereference_suffix = ".*";

const expression_message = "the expression dereferences more than once; one level of " ++
    "dereference is the limit";

const pointer_layers_max: u32 = 8;
const rust_group_scan_max: u32 = 256;
const significant_lookbehind_max: u32 = 16;
const type_message = "the type points at a pointer; one level of dereference is the limit";

pub fn run(context: *const Context, sink: *Sink) void {
    if (context.conventions.pointer_sigils.len == 0) return;

    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language == .go) {
        report_go_stars(context, sink);

        return;
    }

    report_deep_types(context, sink);
    report_deep_dereferences(context, sink);
}

fn report_go_stars(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .go);
    assert(context.source.len <= std.math.maxInt(u32));

    var expressions = context.views(.expression);

    for (0..expressions.remaining) |_| {
        const held = expressions.next() orelse break;
        if (held.go.kind() != .star_expr) continue;
        if (go_star_is_nested(held.go)) continue;

        const chain = go_star_chain(held.go);
        if (chain.layers < 2) continue;

        const span = held.span();
        if (marks_a_boundary(context, span.offset)) continue;

        assert(span.end() <= context.source.len);

        if (go_star_is_type(context, &.{ .innermost = chain.innermost, .outermost = held.go })) {
            sink.report(span, type_message);

            continue;
        }

        const star_last = chain.innermost.token_at(chain.innermost.token_start());

        assert(span.offset < star_last.end());
        assert(star_last.end() <= context.source.len);

        sink.report(
            .between(.{ .start = span.offset, .stop = star_last.end() }),
            expression_message,
        );
    }
}

fn go_star_is_nested(star: GoView) bool {
    assert(star.kind() == .star_expr);
    assert(star.index() < star.tree.count());

    var current = star;

    for (0..pointer_layers_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .paren_expr => current = parent,
            .star_expr => return true,
            else => return false,
        }
    }

    return false;
}

fn go_star_chain(star: GoView) GoStarChain {
    assert(star.kind() == .star_expr);
    assert(star.index() < star.tree.count());

    var current = star;
    var innermost = star;
    var layers: u32 = 1;

    for (0..pointer_layers_max * 2) |_| {
        const child = current.child_first() orelse break;

        switch (child.kind()) {
            .paren_expr => current = child,
            .star_expr => {
                layers += 1;
                innermost = child;
                current = child;
            },
            else => break,
        }
    }

    assert(layers >= 1);
    assert(innermost.kind() == .star_expr);

    return .{ .innermost = innermost, .layers = layers };
}

fn go_star_is_type(
    context: *const Context,
    options: *const struct { innermost: GoView, outermost: GoView },
) bool {
    assert(options.outermost.kind() == .star_expr);
    assert(options.innermost.kind() == .star_expr);

    var current = options.outermost;

    for (0..pointer_layers_max * 2) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .paren_expr => current = parent,
            .chan_type, .ellipsis, .field, .field_list, .func_type, .map_type, .type_spec => {
                return true;
            },
            .array_type => {
                const close = parent.token_first(.bracket_close) orelse return false;
                return current.token_start() > close;
            },
            .type_assert_expr => {
                const dot = parent.token_first(.dot) orelse return false;
                return current.token_start() > dot;
            },
            .value_spec => {
                const equal = parent.token_first(.equal) orelse return true;
                return current.token_start() < equal;
            },
            .index_expr, .index_list_expr => {
                const first = parent.child_first() orelse return false;
                if (first.index() == current.index()) return false;

                current = parent;
            },
            .call_expr => return go_call_star_is_type(context, &.{
                .call = parent,
                .child = current,
                .innermost = options.innermost,
            }),
            else => return false,
        }
    }

    return false;
}

fn go_call_star_is_type(
    context: *const Context,
    options: *const struct { call: GoView, child: GoView, innermost: GoView },
) bool {
    assert(options.call.kind() == .call_expr);
    assert(options.innermost.kind() == .star_expr);

    const callee = options.call.child_first() orelse return false;

    if (callee.index() != options.child.index()) {
        if (callee.kind() != .ident) return false;
        return std.mem.eql(u8, callee.text(context.source), "new");
    }

    const leaf = go_star_leaf(options.innermost) orelse return false;

    return switch (leaf.kind()) {
        .array_type, .chan_type, .func_type, .interface_type, .map_type, .struct_type => true,
        .ident => scan.word_listed(context.grammar.primitive_types, leaf.text(context.source)),
        else => false,
    };
}

fn go_star_leaf(star: GoView) ?GoView {
    assert(star.kind() == .star_expr);
    assert(star.index() < star.tree.count());

    var current = star.child_first() orelse return null;

    for (0..pointer_layers_max) |_| {
        if (current.kind() != .paren_expr) return current;

        current = current.child_first() orelse return null;
    }

    return current;
}

fn report_deep_types(context: *const Context, sink: *Sink) void {
    var held_types = context.views(.type);
    var reported_end: u32 = 0;

    for (0..held_types.remaining) |_| {
        const held = held_types.next() orelse break;
        const span = held.span();

        assert(held.category() == .type);
        assert(span.end() <= context.source.len);

        if (span.offset < reported_end) continue;
        if (pointer_layers(context, held.text(context.source)) < 2) continue;
        if (marks_a_boundary(context, span.offset)) continue;

        reported_end = span.end();

        assert(reported_end >= span.offset);

        sink.report(span, type_message);
    }
}

fn report_deep_dereferences(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;
    if (tokens.len < 2) return;

    assert(context.front.language != .go);
    assert(tokens.len <= std.math.maxInt(u32));

    for (0..tokens.len) |position| {
        const index: u32 = @intCast(position);
        const run_span = dereference_run(context, index) orelse continue;
        const first = tokens[run_span.start];
        const last = tokens[run_span.end];

        if (types.starts_a_type(context, run_span.start)) continue;
        if (marks_a_boundary(context, first.offset)) continue;

        assert(first.offset < last.offset);
        assert(last.end() <= context.source.len);

        sink.report(
            .between(.{ .start = first.offset, .stop = last.end() }),
            expression_message,
        );
    }
}

fn dereference_run(context: *const Context, index: u32) ?TokenRun {
    assert(index < context.tokens.len);
    assert(context.front.language != .go);

    if (sigils_carry_a_caret(context)) return odin_dereference_run(context, index);
    if (context.front.language == .zig) return zig_dereference_run(context, index);
    return rust_dereference_run(context, index);
}

fn odin_dereference_run(context: *const Context, index: u32) ?TokenRun {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(sigils_carry_a_caret(context));

    if (!std.mem.eql(u8, context.text(tokens[index]), caret_sigil)) return null;
    if (types.starts_a_type(context, index)) return null;
    if (postfix_has_outer_dereference(context, index, caret_sigil)) return null;

    var start = index;
    var layers: u32 = 1;

    for (0..pointer_layers_max) |_| {
        const earlier = postfix_previous_dereference(context, start, caret_sigil) orelse break;

        assert(earlier < start);

        start = earlier;
        layers += 1;
    }

    if (layers < 2) return null;
    return .{ .end = index, .start = start };
}

fn zig_dereference_run(context: *const Context, index: u32) ?TokenRun {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .zig);

    if (!std.mem.eql(u8, context.text(tokens[index]), dereference_suffix)) return null;
    if (postfix_has_outer_dereference(context, index, dereference_suffix)) return null;

    var start = index;
    var layers: u32 = 1;

    for (0..pointer_layers_max) |_| {
        const earlier = postfix_previous_dereference(context, start, dereference_suffix) orelse {
            break;
        };

        assert(earlier < start);

        start = earlier;
        layers += 1;
    }

    if (layers < 2) return null;
    return .{ .end = index, .start = start };
}

fn postfix_has_outer_dereference(
    context: *const Context,
    index: u32,
    suffix: []const u8,
) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(suffix.len > 0);

    var cursor = significant_after(tokens, index) orelse return false;

    for (0..pointer_layers_max) |_| {
        const token = tokens[cursor];
        if (std.mem.eql(u8, context.text(token), suffix)) return true;

        if (context.front.language == .zig) {
            const is_dot = token.is_punctuation(.dot) and token.length == 1;

            if (is_dot) {
                const question = significant_after(tokens, cursor) orelse return false;
                if (!std.mem.eql(u8, context.text(tokens[question]), "?")) return false;

                cursor = significant_after(tokens, question) orelse return false;

                continue;
            }
        }

        if (token.is_punctuation(.paren_close)) {
            const open = context.pairs.open_of(cursor) orelse return false;
            if (!opens_a_grouping(context, open)) return false;

            cursor = significant_after(tokens, cursor) orelse return false;

            continue;
        }

        return false;
    }

    return false;
}

fn postfix_previous_dereference(
    context: *const Context,
    index: u32,
    suffix: []const u8,
) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(suffix.len > 0);

    var cursor = significant_before(tokens, index) orelse return null;

    for (0..pointer_layers_max) |_| {
        const token = tokens[cursor];

        if (std.mem.eql(u8, context.text(token), suffix)) {
            assert(cursor < index);

            return cursor;
        }

        if (context.front.language == .zig) {
            if (std.mem.eql(u8, context.text(token), "?")) {
                const dot = significant_before(tokens, cursor) orelse return null;
                if (!tokens[dot].is_punctuation(.dot)) return null;
                if (tokens[dot].length != 1) return null;

                cursor = significant_before(tokens, dot) orelse return null;

                continue;
            }
        }

        if (token.is_punctuation(.paren_close)) {
            const open = context.pairs.open_of(cursor) orelse return null;
            if (!opens_a_grouping(context, open)) return null;

            cursor = significant_before(tokens, cursor) orelse return null;

            continue;
        }

        return null;
    }

    return null;
}

fn rust_dereference_run(context: *const Context, index: u32) ?TokenRun {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language != .go);

    if (!rust_is_unary_star(context, index)) return null;
    if (rust_has_outer_dereference(context, index)) return null;

    var cursor = index;
    var end = index;
    var layers: u32 = 1;

    for (0..pointer_layers_max * 2) |_| {
        const next = significant_after(tokens, cursor) orelse break;
        const token = tokens[next];

        if (token.is_punctuation(.star)) {
            if (types.starts_a_type(context, next)) break;

            layers += 1;
            end = next;
            cursor = next;

            continue;
        }

        if (token.is_punctuation(.paren_open)) {
            if (!rust_grouping_wraps_deref(context, next)) break;

            cursor = next;

            continue;
        }

        break;
    }

    if (layers < 2) return null;

    assert(end > index);

    return .{ .end = end, .start = index };
}

fn rust_is_unary_star(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    if (!tokens[index].is_punctuation(.star)) return false;
    if (types.starts_a_type(context, index)) return false;

    const previous = significant_before(tokens, index) orelse return true;
    return !tokens[previous].ends_a_value();
}

fn rust_has_outer_dereference(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].is_punctuation(.star));

    var cursor = index;

    for (0..pointer_layers_max) |_| {
        const previous = significant_before(tokens, cursor) orelse return false;
        const token = tokens[previous];

        if (token.is_punctuation(.star)) return rust_is_unary_star(context, previous);

        if (token.is_punctuation(.paren_open)) {
            if (!rust_grouping_wraps_deref(context, previous)) return false;

            cursor = previous;

            continue;
        }

        return false;
    }

    return false;
}

fn rust_grouping_wraps_deref(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.paren_open));

    var open_current = open;
    var close_current: u32 = 0;

    for (0..pointer_layers_max) |_| {
        const close = context.pairs.partner_of(open_current) orelse return false;
        if (close <= open_current + 1) return false;
        if (rust_paren_has_postfix_tail(context, close)) return false;

        close_current = close;

        const inner = significant_after(tokens, open_current) orelse return false;
        if (inner >= close) return false;
        if (!tokens[inner].is_punctuation(.paren_open)) break;

        const inner_close = context.pairs.partner_of(inner) orelse return false;
        if (inner_close >= close) return false;

        if (!rust_group_has_no_tail(tokens, .{ .close = close, .start = inner_close + 1 })) {
            return false;
        }

        open_current = inner;
    }

    if (close_current <= open_current + 1) return false;

    return rust_group_body_is_deref(context, .{
        .close = close_current,
        .start = open_current + 1,
    });
}

fn rust_paren_has_postfix_tail(context: *const Context, close: u32) bool {
    const tokens = context.tokens;

    assert(close < tokens.len);
    assert(tokens[close].is_punctuation(.paren_close));

    const after = significant_after(tokens, close) orelse return false;
    const trailing = tokens[after];
    if (trailing.is_punctuation(.dot)) return true;
    if (trailing.is_punctuation(.bracket_open)) return true;
    if (trailing.is_punctuation(.paren_open)) return true;
    return std.mem.eql(u8, context.text(trailing), "?");
}

fn rust_group_body_is_deref(
    context: *const Context,
    bounds: struct { close: u32, start: u32 },
) bool {
    const tokens = context.tokens;

    assert(bounds.start < bounds.close);
    assert(bounds.close < tokens.len);

    var cursor = bounds.start;
    var saw_star = false;

    for (0..rust_group_scan_max) |_| {
        if (cursor >= bounds.close) return saw_star;

        const token = tokens[cursor];

        if (!Token.is_significant(token.kind)) {
            cursor += 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            const partner = context.pairs.partner_of(cursor) orelse return false;
            if (partner >= bounds.close) return false;
            if (!saw_star) return false;

            cursor = partner + 1;

            continue;
        }

        if (token.is_punctuation(.star)) {
            if (!saw_star) {
                saw_star = true;
                cursor += 1;

                continue;
            }

            if (rust_is_unary_star(context, cursor)) {
                cursor += 1;

                continue;
            }

            return false;
        }

        if (!saw_star) return false;
        if (!rust_continues_deref_operand(context, token)) return false;

        cursor += 1;
    }

    return false;
}

fn rust_group_has_no_tail(tokens: []const Token, bounds: struct { close: u32, start: u32 }) bool {
    assert(bounds.start <= bounds.close);
    assert(bounds.close < tokens.len);

    for (tokens[bounds.start..bounds.close]) |token| {
        if (Token.is_significant(token.kind)) return false;
    }

    return true;
}

fn rust_continues_deref_operand(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const continues = switch (token.kind) {
        .identifier, .number => true,
        .punctuation => |punctuation| switch (punctuation) {
            .colon => context.is_path_separator(token),
            .dot => true,
            else => false,
        },
        else => false,
    };

    if (continues) assert(token.kind != .string);

    return continues;
}

fn marks_a_boundary(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (types.line_marks_a_boundary(context, offset)) return true;
    if (types.signature_marks_a_boundary(context, offset)) return true;

    const index = context.lexer_index_at(offset) orelse return false;

    assert(index < context.tokens.len);

    return types.nests_a_boundary(context, index);
}

fn opens_a_grouping(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.paren_open));

    const previous = significant_before(tokens, open) orelse return true;
    const token = tokens[previous];
    if (token.kind == .identifier) return false;
    if (token.is_punctuation(.bracket_close)) return false;
    if (std.mem.eql(u8, context.text(token), dereference_suffix)) return false;
    if (std.mem.eql(u8, context.text(token), caret_sigil)) return false;
    if (std.mem.eql(u8, context.text(token), "?")) return false;

    if (token.is_punctuation(.paren_close)) {
        const earlier = context.pairs.open_of(previous) orelse return false;
        const head = significant_before(tokens, earlier) orelse return false;
        return tokens[head].is_keyword(.branch);
    }

    return true;
}

fn significant_after(tokens: []const Token, index: u32) ?u32 {
    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    var cursor = index;

    for (0..significant_lookbehind_max) |_| {
        if (cursor + 1 >= tokens.len) return null;

        cursor += 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor > index);

            return cursor;
        }
    }

    assert(cursor > index);

    return null;
}

fn significant_before(tokens: []const Token, index: u32) ?u32 {
    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    var cursor = index;

    for (0..significant_lookbehind_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < index);

            return cursor;
        }
    }

    assert(cursor < index);

    return null;
}

fn sigils_carry_a_caret(context: *const Context) bool {
    const sigils = context.conventions.pointer_sigils;

    assert(sigils.len > 0);

    for (sigils) |sigil| {
        assert(sigil.len > 0);

        if (std.mem.eql(u8, sigil, caret_sigil)) return true;
    }

    return false;
}

fn pointer_layers(context: *const Context, text: []const u8) u32 {
    assert(text.len <= context.source.len);

    const sigils = context.conventions.pointer_sigils;
    var rest = text;
    var layers: u32 = 0;

    assert(sigils.len > 0);

    for (0..pointer_layers_max) |_| {
        rest = pointer_prefix_skipped(rest);

        const length = sigil_length(sigils, rest) orelse break;

        assert(length > 0);
        assert(length <= rest.len);

        rest = rest[length..];
        layers += 1;
    }

    assert(layers <= pointer_layers_max);

    return layers;
}

fn pointer_prefix_skipped(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = text;

    for (0..types.pointer_qualifiers_max) |_| {
        rest = types.pointer_qualifiers_skipped(rest);

        if (rest.len == 0) break;
        if (rest[0] != '(') break;

        rest = rest[1..];
    }

    assert(rest.len <= text.len);

    return rest;
}

fn sigil_length(sigils: []const []const u8, rest: []const u8) ?u32 {
    assert(sigils.len > 0);
    assert(rest.len <= std.math.maxInt(u32));

    for (sigils) |sigil| {
        assert(sigil.len > 0);

        if (!std.mem.startsWith(u8, rest, sigil)) continue;

        if (sigil[0] == '[') {
            if (sigil[sigil.len - 1] != ']') return types.group_length(rest);
        }

        assert(rest.len >= sigil.len);

        return @intCast(sigil.len);
    }

    return null;
}

test "a zig double dereference is reported" {
    const source = "pub fn store(entry: anytype) void {\n    entry.value_ptr.*.* = 1;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 20 }});
}

test "a zig single dereference is quiet" {
    const source = "pub fn store(entry: anytype) void {\n    entry.value_ptr.* = 1;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig out parameter of a c abi signature is at the boundary" {
    const source = "pub fn read(\n    out: **u8,\n    count: usize,\n) callconv(.c) void {\n" ++
        "    _ = out;\n    _ = count;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig double pointer of a plain signature still reports" {
    const source = "pub fn read(\n    out: **u8,\n    count: usize,\n) void {\n" ++
        "    _ = out;\n    _ = count;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 10 }});
}

test "a zig double pointer inside an opaque container is at the boundary" {
    const source = "pub const Config = opaque {\n    pub fn load(out: **Config) void {\n" ++
        "        _ = out;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig sentinel pointer and an aligned pointer are layers" {
    const outer = "pub fn f(p: *[*:0]u8) void {\n    _ = p;\n}\n";
    const inner = "pub fn f(p: [*:0]*u8) void {\n    _ = p;\n}\n";
    const many = "pub fn f(p: [*][*:0]u8) void {\n    _ = p;\n}\n";
    const optional = "pub fn f(p: [*:null]?[*:0]const u8) void {\n    _ = p;\n}\n";
    const aligned = "pub fn f(p: *align(8) *u8) void {\n    _ = p;\n}\n";

    try testing.expect_anchors(@This(), .zig, outer, &.{.{ 1, 13 }});
    try testing.expect_anchors(@This(), .zig, inner, &.{.{ 1, 13 }});
    try testing.expect_anchors(@This(), .zig, many, &.{.{ 1, 13 }});
    try testing.expect_anchors(@This(), .zig, optional, &.{.{ 1, 13 }});
    try testing.expect_anchors(@This(), .zig, aligned, &.{.{ 1, 13 }});
}

test "a zig multi-line extern prototype is at the boundary" {
    const bare = "pub extern fn a1(\n    x: **T,\n) void;\n";
    const named = "pub extern \"c\" fn a2(\n    x: **T,\n) void;\n";
    const conventional = "pub extern \"ntdll\" fn a3(\n    x: **T,\n) callconv(.winapi) void;\n";

    try testing.expect_quiet(@This(), .zig, bare);
    try testing.expect_quiet(@This(), .zig, named);
    try testing.expect_quiet(@This(), .zig, conventional);
}

test "a marker word in a comment is no boundary for a double pointer" {
    const source = "pub fn read(out: **u8) void { // the extern header\n    _ = out;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 1, 18 }});
}

test "a zig parenthesized pointer, chained unwrap, and block-first dereference report" {
    const grouped_type = "pub fn f(slot: *(*const u8)) void {\n    _ = slot;\n}\n";
    const unwrapped = "pub fn f(a: anytype) void {\n    _ = a.*.?.*;\n}\n";
    const grouped_deref = "pub fn f(a: anytype) void {\n    _ = (a.*).*;\n}\n";
    const call_deref = "pub fn f(a: anytype) void {\n    _ = foo(a.*).*;\n}\n";
    const block_first = "pub fn f(a: anytype) void {\n    a.*.* = 1;\n}\n";

    try testing.expect_findings(@This(), .zig, grouped_type, &.{type_message});
    try testing.expect_findings(@This(), .zig, unwrapped, &.{expression_message});
    try testing.expect_findings(@This(), .zig, grouped_deref, &.{expression_message});
    try testing.expect_quiet(@This(), .zig, call_deref);
    try testing.expect_findings(@This(), .zig, block_first, &.{expression_message});
}

test "parenthesized double dereferences report in go, rust, and odin" {
    const go_source = "package main\n\nfunc f(p **int) int {\n\treturn *(*p)\n}\n";
    const go_field = "package main\n\nfunc f(p **Node) int {\n\treturn *(*p).next\n}\n";
    const go_mul = "package main\n\nfunc f(a int, b *int) int {\n\treturn a * (*b)\n}\n";
    const rust_source = "fn f(p: &&u8) -> u8 {\n    *(*p)\n}\n";
    const rust_field = "fn f(p: &&Node) -> u8 {\n    *(*p).next\n}\n";
    const rust_mul = "fn f(a: u8, b: &u8) -> u8 {\n    a * (*b)\n}\n";
    const odin_source = "package main\n\nf :: proc(p: ^^int) -> int {\n\treturn (p^)^ \n}\n";
    const odin_call = "package main\n\nf :: proc(p: ^^int) -> int {\n\treturn foo(p^)^ \n}\n";

    try testing.expect_findings(@This(), .go, go_source, &.{ type_message, expression_message });
    try testing.expect_findings(@This(), .go, go_field, &.{type_message});
    try testing.expect_quiet(@This(), .go, go_mul);

    try testing.expect_findings(@This(), .rust, rust_source, &.{
        type_message,
        expression_message,
    });
    try testing.expect_findings(@This(), .rust, rust_field, &.{type_message});
    try testing.expect_quiet(@This(), .rust, rust_mul);

    try testing.expect_findings(@This(), .odin, odin_source, &.{
        type_message,
        expression_message,
    });
    try testing.expect_findings(@This(), .odin, odin_call, &.{type_message});
}

test "go double pointers in every type position report once with the type message" {
    const cases = [_][]const u8{
        "package main\n\nfunc g() **int {\n\treturn nil\n}\n",
        "package main\n\ntype L **int\n",
        "package main\n\ntype L2 = **int\n",
        "package main\n\nfunc f() {\n\tvar s []**int\n\t_ = s\n}\n",
        "package main\n\nfunc f() {\n\tvar a [4]**int\n\t_ = a\n}\n",
        "package main\n\nfunc f() {\n\tvar m map[string]**int\n\t_ = m\n}\n",
        "package main\n\nfunc f() {\n\tvar c chan **int\n\t_ = c\n}\n",
        "package main\n\nfunc g2() (**int, error) {\n\treturn nil, nil\n}\n",
        "package main\n\nfunc r(fn func(**int)) {\n\t_ = fn\n}\n",
        "package main\n\nfunc f(p ***int) {\n\t_ = p\n}\n",
        "package main\n\nfunc f(p *(*int)) {\n\t_ = p\n}\n",
    };

    const quiet = "package main\n\nfunc f(a int, b *int, s []*int, p *[]int) int {\n" ++
        "\t_ = s\n\t_ = p\n\treturn a * *b\n}\n";

    for (cases) |source| {
        try testing.expect_findings(@This(), .go, source, &.{type_message});
    }

    try testing.expect_quiet(@This(), .go, quiet);
}

test "a triple dereference reports once anchored on the run in every language" {
    const go_source = "package main\n\nfunc f(p ***int) int {\n\treturn ***p\n}\n";
    const rust_source = "fn f(p: &&&u8) -> u8 {\n    ***p\n}\n";
    const odin_source = "package main\n\nf :: proc(p: ^^^int) -> int {\n\treturn p^^^\n}\n";
    const zig_source = "pub fn f(p: anytype) u8 {\n    return p.*.*.*;\n}\n";

    try testing.expect_findings(@This(), .go, go_source, &.{ type_message, expression_message });
    try testing.expect_anchors(@This(), .go, go_source, &.{ .{ 3, 10 }, .{ 4, 9 } });

    try testing.expect_findings(@This(), .rust, rust_source, &.{
        type_message,
        expression_message,
    });
    try testing.expect_anchors(@This(), .rust, rust_source, &.{ .{ 1, 9 }, .{ 2, 5 } });

    try testing.expect_findings(@This(), .odin, odin_source, &.{
        type_message,
        expression_message,
    });
    try testing.expect_anchors(@This(), .odin, odin_source, &.{ .{ 3, 14 }, .{ 4, 10 } });

    try testing.expect_findings(@This(), .zig, zig_source, &.{expression_message});
    try testing.expect_anchors(@This(), .zig, zig_source, &.{.{ 2, 13 }});
}
