const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const JavascriptKind = scylla.javascript.Kind;
const MacroBodies = @import("../macro_bodies.zig");
const OdinKind = scylla.odin.Kind;
const OdinView = scylla.odin.View;
const PythonKind = scylla.python.Kind;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;

const OdinHeader = struct {
    spaces: u32,
    tabs: u32,
};

const Openers = struct {
    count: u32,
    depth_unheld: u32,
    positions: [opener_count_max]u32,

    const empty: Openers = .{ .count = 0, .depth_unheld = 0, .positions = undefined };

    fn step(openers: *Openers, context: *const Context, index: u32) void {
        assert(index < context.tokens.len);
        assert(openers.count <= opener_count_max);

        const token = context.tokens[index];

        if (opens_a_substitution(context, token)) {
            if (openers.count == opener_count_max) {
                openers.depth_unheld += 1;
            } else {
                openers.positions[openers.count] = index;
                openers.count += 1;
            }

            return;
        }

        if (closes_a_substitution(context, token)) {
            if (openers.depth_unheld > 0) {
                openers.depth_unheld -= 1;
            } else if (openers.count > 0) {
                openers.count -= 1;
            } else {}

            return;
        }

        const classified = scylla.Brackets.classify(context.source, token) orelse return;

        if (classified.opens) {
            if (openers.count == opener_count_max) {
                openers.depth_unheld += 1;
            } else {
                openers.positions[openers.count] = index;
                openers.count += 1;
            }

            return;
        }

        if (openers.depth_unheld > 0) {
            openers.depth_unheld -= 1;
        } else if (openers.count > 0) {
            openers.count -= 1;
        } else {}
    }

    fn innermost(openers: *const Openers) ?u32 {
        assert(openers.count <= opener_count_max);

        if (openers.depth_unheld > 0) return null;
        if (openers.count == 0) return null;

        const position = openers.positions[openers.count - 1];

        if (openers.count > 1) assert(openers.positions[openers.count - 2] < position);

        return position;
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use 4 spaces of indentation, rather than 2 spaces, as that is more " ++
                "obvious to the eye at a distance.\"",
        },
    },
    .code = "TS029",
    .default_on = true,
    .description = "Indentation is four spaces per level, with no tabs, so a file reads the " ++
        "same everywhere.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "four-space-indent",
    .severity = .information,
    .summary = "Indent by four spaces, not two and not tabs",
    .url = "",
};

const asm_indent_columns: u32 = 2;
const asm_word = "asm";
const async_word = "async";
const backslash_byte: u8 = '\\';
const case_word = "case";
const closure_bar = "|";
const closure_parameter_tokens_max: u32 = 256;
const for_word = "for";
const from_word = "from";
const import_word = "import";
const in_word = "in";
const indent_columns: u32 = 4;
const match_word = "match";
const odin_case_align_columns: u32 = 5;
const odin_for_align_columns: u32 = 4;
const odin_if_align_columns: u32 = 3;
const opener_count_max: u32 = scylla.limits.bracket_depth_max;
const search_steps_max: u32 = 34;

const python_continuation_openers = [_][]const u8{
    "assert",
    "await",
    "del",
    "elif",
    "except",
    "global",
    "if",
    "import",
    "nonlocal",
    "raise",
    "return",
    "while",
    "with",
};

const volatile_word = "volatile";
const with_word = "with";
const yield_word = "yield";

comptime {
    assert(asm_indent_columns < indent_columns);
    assert(indent_columns % asm_indent_columns == 0);
}

pub fn run(context: *const Context, sink: *Sink) void {
    const token_count: u32 = @intCast(context.tokens.len);
    var bodies: MacroBodies = .empty;
    var continuation_column: ?u32 = null;
    var cursor: u32 = 0;
    var openers: Openers = .empty;
    var parameters_end: u32 = 0;

    for (0..context.line_count()) |line_index| {
        const line: u32 = @intCast(line_index);
        const span = context.line_span(line);

        while (cursor < token_count) : (cursor += 1) {
            if (context.tokens[cursor].end() > span.offset) break;

            openers.step(context, cursor);

            if (closure_parameters_end(context, cursor)) |end| {
                parameters_end = @max(parameters_end, end);
            }
        }

        assert(cursor <= token_count);

        const aligned_column = continuation_column;

        continuation_column = next_continuation_column(context, line, aligned_column);

        const text = context.line_text(line);
        const indent = std.mem.findNone(u8, text, " \t") orelse continue;
        const first = span.offset + @as(u32, @intCast(indent));

        if (raw_text_line(context, .{ .cursor = cursor, .first = first })) continue;
        if (bodies.inside(context, cursor)) continue;

        if (continues_closure_parameters(context, .{
            .cursor = cursor,
            .end = parameters_end,
        })) continue;

        if (aligns_under_an_opener(context, &openers, text[0..indent])) continue;
        if (aligns_after_backslash(text[0..indent], aligned_column)) continue;
        if (aligns_in_odin_header(context, first, text[0..indent])) continue;

        indent_check(context, sink, &.{
            .columns_per_level = level_columns(context, &openers),
            .leading = text[0..indent],
            .span = span,
        });
    }
}

fn level_columns(context: *const Context, openers: *const Openers) u32 {
    assert(openers.count <= opener_count_max);

    if (context.front.language != .zig) return indent_columns;

    for (openers.positions[0..openers.count]) |position| {
        if (opens_an_asm(context, position)) return asm_indent_columns;
    }

    return indent_columns;
}

fn opens_an_asm(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(context.front.language == .zig);

    if (!tokens[open].is_punctuation(.paren_open)) return false;

    var before = context.significant_before(open) orelse return false;

    if (std.mem.eql(u8, context.text(tokens[before]), volatile_word)) {
        before = context.significant_before(before) orelse return false;
    }

    assert(before < open);

    return std.mem.eql(u8, context.text(tokens[before]), asm_word);
}

fn aligns_under_an_opener(
    context: *const Context,
    openers: *const Openers,
    leading: []const u8,
) bool {
    if (context.conventions.indent_with_tabs) return false;
    if (std.mem.findScalar(u8, leading, '\t') != null) return false;

    const open = openers.innermost() orelse return false;
    const element = open + 1;

    assert(open < context.tokens.len);

    if (element >= context.tokens.len) return false;

    const opener = context.tokens[open];
    const first = context.tokens[element];
    const between = context.source[opener.end()..first.offset];

    assert(opener.end() <= first.offset);

    if (first.kind == .comment) return false;
    if (first.kind == .newline) return false;
    if (std.mem.findScalar(u8, between, '\n') != null) return false;

    const line_start = context.line_span(context.line_of(first.offset)).offset;
    const before = context.source[line_start..first.offset];

    assert(line_start <= opener.offset);

    if (std.mem.findScalar(u8, before, '\t') != null) return false;
    return column_count(before) == leading.len;
}

fn aligns_after_backslash(leading: []const u8, column: ?u32) bool {
    const expected = column orelse return false;

    assert(expected > 0);
    assert(leading.len <= std.math.maxInt(u32));

    if (std.mem.findScalar(u8, leading, '\t') != null) return false;
    return leading.len == expected;
}

fn aligns_in_odin_header(context: *const Context, first: u32, leading: []const u8) bool {
    assert(first <= context.source.len);
    assert(leading.len <= context.source.len);

    if (context.front.language != .odin) return false;

    const tabs = std.mem.findNone(u8, leading, "\t") orelse return false;
    if (tabs == 0) return false;

    const spaces = leading[tabs..];
    if (std.mem.findNone(u8, spaces, " ") != null) return false;

    const token_index = context.lexer_index_from(first);
    if (token_index >= context.tokens.len) return false;

    const header = odin_enclosing_header(context, token_index) orelse return false;

    assert(header.spaces > 0);
    assert(header.tabs > 0);

    return tabs >= header.tabs and spaces.len == header.spaces;
}

fn odin_enclosing_header(context: *const Context, token_index: u32) ?OdinHeader {
    assert(context.front.language == .odin);
    assert(token_index < context.tokens.len);

    if (context.front.node_count() == 0) return null;

    const root = context.front.root_as(OdinView);
    const nodes = root.tree.slice();
    if (nodes.len == 0) return null;
    if (nodes[0].token_start > token_index) return null;

    var low: u32 = 0;
    var high: u32 = @intCast(nodes.len);

    for (0..search_steps_max) |_| {
        if (low + 1 >= high) break;

        const middle = low + (high - low) / 2;

        if (nodes[middle].token_start <= token_index) {
            low = middle;
        } else {
            high = middle;
        }
    } else unreachable;

    assert(low < nodes.len);
    assert(nodes[low].token_start <= token_index);

    var cursor: ?u32 = low;

    for (0..nodes.len) |_| {
        const held = cursor orelse return null;

        if (nodes[held].token_end > token_index) {
            if (odin_header_at(context, root.at(held), token_index)) |header| return header;
        }

        cursor = root.tree.parent_of(held);
    }

    return null;
}

fn odin_header_at(context: *const Context, view: OdinView, token_index: u32) ?OdinHeader {
    assert(context.front.language == .odin);
    assert(token_index < context.tokens.len);
    assert(view.span().end() <= context.source.len);

    const specification: struct { keyword: OdinKind, spaces: u32 } = switch (view.kind()) {
        .else_if_clause, .if_statement => .{
            .keyword = .if_keyword,
            .spaces = odin_if_align_columns,
        },
        .for_statement => blk: {
            if (view.token_first(.in_keyword) != null) return null;

            break :blk .{ .keyword = .for_keyword, .spaces = odin_for_align_columns };
        },
        .switch_case => .{ .keyword = .case_keyword, .spaces = odin_case_align_columns },
        else => return null,
    };

    const keyword = view.token_first(specification.keyword) orelse return null;
    if (token_index <= keyword) return null;

    const limit = odin_header_limit(view) orelse return null;
    if (token_index >= limit) return null;

    const header_line = context.line_text(context.line_of(context.tokens[keyword].offset));
    const header_tabs = std.mem.findNone(u8, header_line, "\t") orelse return null;
    if (header_tabs == 0) return null;

    return .{ .spaces = specification.spaces, .tabs = @intCast(header_tabs) };
}

fn odin_header_limit(view: OdinView) ?u32 {
    assert(view.node < view.tree.count());

    if (view.kind() == .switch_case) return view.token_first(.colon);
    if (view.token_first(.do_keyword)) |do_token| return do_token;

    const body = view.child_first_of(.block) orelse return null;

    assert(body.node > view.node);

    return body.token_start();
}

fn next_continuation_column(context: *const Context, line: u32, current: ?u32) ?u32 {
    assert(line < context.line_count());

    if (current) |held| assert(held > 0);
    if (context.front.language != .python) return null;
    if (!ends_with_continuation_backslash(context, line)) return null;
    if (current != null) return current;
    return backslash_item_column(context, line);
}

fn ends_with_continuation_backslash(context: *const Context, line: u32) bool {
    assert(line < context.line_count());
    assert(context.front.language == .python);

    const span = context.line_span(line);
    const trimmed = std.mem.trimEnd(u8, context.span_text(span), "\r");
    if (trimmed.len == 0) return false;
    if (trimmed[trimmed.len - 1] != backslash_byte) return false;

    const offset = span.offset + @as(u32, @intCast(trimmed.len - 1));
    const tokens = context.tokens_in(span);
    var has_code = false;

    for (tokens) |token| {
        if (token.offset <= offset) {
            if (token.end() > offset) return false;
        }

        if (is_visible_code_token(token)) {
            if (token.end() <= offset) has_code = true;
        }
    }

    return has_code;
}

fn backslash_item_column(context: *const Context, line: u32) ?u32 {
    assert(line < context.line_count());
    assert(context.front.language == .python);

    const span = context.line_span(line);
    const tokens = context.tokens_in(span);
    const item_index = backslash_item_index(context, tokens) orelse return null;
    const item = tokens[item_index];
    const before = context.source[span.offset..item.offset];

    assert(item.offset >= span.offset);

    if (std.mem.findScalar(u8, before, '\t') != null) return null;

    const column = column_count(before);
    if (column == 0) return null;
    return column;
}

fn opens_a_pattern_match(context: *const Context, token: Token) bool {
    assert(context.front.language == .python);
    assert(token.end() <= context.source.len);

    const word = context.text(token);

    if (std.mem.eql(u8, word, match_word)) {
        const held = context.view_at(.match, token.offset) orelse return false;
        return held.span().offset == token.offset;
    }

    if (!std.mem.eql(u8, word, case_word)) return false;

    const held = context.view_at(.branch, token.offset) orelse return false;

    return held.span().offset == token.offset;
}

fn backslash_item_index(context: *const Context, tokens: []const Token) ?u32 {
    assert(tokens.len <= context.tokens.len);
    assert(context.front.language == .python);

    const first = next_code_token(tokens, 0) orelse return null;
    const word = context.text(tokens[first]);

    if (std.mem.eql(u8, word, from_word)) {
        const imported = word_at_depth_zero(context, tokens, first + 1, import_word) orelse {
            return null;
        };

        return next_code_token(tokens, imported + 1);
    }

    if (std.mem.eql(u8, word, async_word)) {
        const second = next_code_token(tokens, first + 1) orelse return null;
        const second_word = context.text(tokens[second]);

        if (std.mem.eql(u8, second_word, with_word)) return next_code_token(tokens, second + 1);

        if (std.mem.eql(u8, second_word, for_word)) {
            const target = word_at_depth_zero(context, tokens, second + 1, in_word) orelse {
                return null;
            };

            return next_code_token(tokens, target + 1);
        }

        return null;
    }

    if (std.mem.eql(u8, word, yield_word)) {
        const second = next_code_token(tokens, first + 1) orelse return null;
        if (std.mem.eql(u8, context.text(tokens[second]), from_word)) {
            return next_code_token(tokens, second + 1);
        }

        return second;
    }

    if (std.mem.eql(u8, word, for_word)) {
        const target = word_at_depth_zero(context, tokens, first + 1, in_word) orelse return null;
        return next_code_token(tokens, target + 1);
    }

    if (scan.word_in(&python_continuation_openers, word)) return next_code_token(tokens, first + 1);
    if (opens_a_pattern_match(context, tokens[first])) return next_code_token(tokens, first + 1);

    const assigned = assign_at_depth_zero(tokens, first + 1) orelse return null;
    return next_code_token(tokens, assigned + 1);
}

fn is_visible_code_token(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.length == 0) return false;

    const visible = switch (token.kind) {
        .block_end, .block_start, .comment, .newline => false,
        else => true,
    };

    if (visible) assert(token.kind != .comment);

    return visible;
}

fn next_code_token(tokens: []const Token, start: u32) ?u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[start..], start..) |token, index| {
        if (is_visible_code_token(token)) return @intCast(index);
    }

    return null;
}

fn word_at_depth_zero(
    context: *const Context,
    tokens: []const Token,
    start: u32,
    word: []const u8,
) ?u32 {
    assert(start <= tokens.len);
    assert(word.len > 0);

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, index| {
        if (token.opens_a_group()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!is_visible_code_token(token)) continue;
        if (std.mem.eql(u8, context.text(token), word)) return @intCast(index);
    }

    return null;
}

fn assign_at_depth_zero(tokens: []const Token, start: u32) ?u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, index| {
        if (token.opens_a_group()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (is_python_assign_operator(token)) return @intCast(index);
    }

    return null;
}

fn is_python_assign_operator(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const kind = token.exact_kind(PythonKind) orelse return false;

    const assigns = switch (kind) {
        .ampersand_equal,
        .at_equal,
        .bar_equal,
        .caret_equal,
        .equal,
        .greater_greater_equal,
        .less_less_equal,
        .minus_equal,
        .percent_equal,
        .plus_equal,
        .slash_equal,
        .slash_slash_equal,
        .star_equal,
        .star_star_equal,
        => true,
        else => false,
    };

    if (assigns) assert(token.length > 0);

    return assigns;
}

fn column_count(text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(std.mem.findScalar(u8, text, '\t') == null);

    var columns: u32 = 0;

    for (text) |byte| {
        if (byte & 0xc0 != 0x80) columns += 1;
    }

    assert(columns <= text.len);

    return columns;
}

fn closure_parameters_end(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (!tokens[index].is_keyword(.lambda)) return null;
    if (!std.mem.eql(u8, context.text(tokens[index]), closure_bar)) return null;

    var cursor = index + 1;

    for (0..closure_parameter_tokens_max) |_| {
        if (cursor >= tokens.len) return null;

        const token = tokens[cursor];

        if (token.opens_a_group_or_block()) {
            const partner = context.pairs.partner_of(cursor) orelse return null;

            assert(partner > cursor);

            cursor = partner + 1;

            continue;
        }

        if (std.mem.eql(u8, context.text(token), closure_bar)) return token.offset;

        cursor += 1;
    }

    return null;
}

fn continues_closure_parameters(
    context: *const Context,
    options: struct { cursor: u32, end: u32 },
) bool {
    assert(options.cursor <= context.tokens.len);
    assert(options.end <= context.source.len);

    if (options.cursor == context.tokens.len) return false;
    return context.tokens[options.cursor].offset <= options.end;
}

fn raw_text_line(context: *const Context, options: struct { cursor: u32, first: u32 }) bool {
    assert(options.first <= context.source.len);
    assert(options.cursor <= context.tokens.len);

    for (context.tokens[options.cursor..]) |token| {
        if (token.offset > options.first) return false;
        if (javascript_code_token(context, token)) continue;

        switch (token.kind) {
            .comment, .string => return true,
            else => {},
        }
    }

    return false;
}

fn javascript_code_token(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    const kind = token.exact_kind(JavascriptKind) orelse return false;

    return kind == .brace_close or kind == .jsx_chars or kind == .jsx_entity or kind == .regex;
}

fn closes_a_substitution(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .string) return false;

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    return token.exact_kind(JavascriptKind) == .brace_close;
}

fn opens_a_substitution(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    return token.exact_kind(JavascriptKind) == .substitution_start;
}

fn indent_check(
    context: *const Context,
    sink: *Sink,
    options: *const struct { columns_per_level: u32, leading: []const u8, span: Span },
) void {
    assert(options.leading.len <= options.span.length);
    assert(options.columns_per_level > 0);
    assert(indent_columns % options.columns_per_level == 0);

    if (context.conventions.indent_with_tabs) {
        if (std.mem.findScalar(u8, options.leading, ' ') != null) {
            sink.report(
                .{ .offset = options.span.offset, .length = @intCast(options.leading.len) },
                "the line indents with spaces where the language's formatter indents with tabs",
            );
        }

        return;
    }

    if (std.mem.findScalar(u8, options.leading, '\t')) |at| {
        const tab: Span = .{ .offset = options.span.offset + @as(u32, @intCast(at)), .length = 1 };

        sink.report(tab, "the line indents with a tab");

        return;
    }

    const columns: u32 = @intCast(options.leading.len);
    if (columns % options.columns_per_level == 0) return;

    sink.report_formatted(
        .{ .offset = options.span.offset, .length = columns },
        "the line indents {d} columns, which is not a multiple of {d}",
        .{ columns, options.columns_per_level },
    );
}

test "a whitespace only line is quiet under crlf" {
    const source = "fn f() {\r\n    let value = 1;\r\n \r\n    let other = 2;\r\n}\r\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a tab indent is reported" {
    var findings = try testing.analyze(@This(), .rust, "fn f() {\n\tlet value = 1;\n}\n");
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "every offending line is reported after a tab" {
    const source = "fn f() {\n\tlet value = 1;\n  let other = 2;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
}

test "a tab language reports spaces and keeps tabs" {
    const spaced = "package main\n\nfunc f() {\n    return\n}\n";
    var findings = try testing.analyze(@This(), .go, spaced);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "spaces") != null);

    const tabbed = "package main\n\nfunc f() {\n\tif true {\n\t\treturn\n\t}\n}\n";

    try testing.expect_quiet(@This(), .go, tabbed);
}

test "a three space indent is reported" {
    var findings = try testing.analyze(@This(), .rust, "fn f() {\n   let value = 1;\n}\n");
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "3 columns") != null);
}

test "a four space indent is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    let value = 1;\n}\n");
}

test "an indent inside text is not an indent" {
    try testing.expect_quiet(@This(), .rust, "fn helper() {\n    let a = \"\n  x\n\";\n}\n");

    const comment = "fn helper() {\n    /*\n  x\n    */\n    let a = 1;\n}\n";

    try testing.expect_quiet(@This(), .rust, comment);
}

test "a comment further down does not excuse this line" {
    const source = "fn helper() {\n  let a = 1;\n    // Note here.\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a line aligned under an open bracket's first element is a continuation" {
    const aligned = "def attrib(default: None = ...,\n           validator: None = ...,\n" ++
        "           repr: bool = ...) -> Any: ...\n";

    const rust = "extern \"C\" {\n    pub fn getsockopt(sockfd: c_int,\n" ++
        "                      level: c_int) -> c_int;\n}\n";

    const short = "def attrib(default: None = ...,\n" ++
        "          validator: None = ...) -> Any: ...\n";

    const hanging = "def run():\n    value = call(\n      first,\n    )\n";

    try testing.expect_quiet(@This(), .python, aligned);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_anchors(@This(), .python, short, &.{.{ 2, 1 }});
    try testing.expect_anchors(@This(), .python, hanging, &.{.{ 3, 1 }});
}

test "a closure parameter pattern spanning lines is a continuation" {
    const aligned = "fn release() {\n    CURRENT.with(\n        |LocalData {\n" ++
        "             ctx,\n             wake,\n         }| {\n            ctx.set(1);\n" ++
        "        },\n    );\n}\n";

    const body = "fn release() {\n    CURRENT.with(|value| {\n         value.set(1);\n" ++
        "    });\n}\n";

    try testing.expect_quiet(@This(), .rust, aligned);
    try testing.expect_anchors(@This(), .rust, body, &.{.{ 3, 1 }});
}

test "a tab is reported where it stands" {
    const source = "fn helper() {\n    \tlet a = 1;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    const at = findings.span(0);

    try std.testing.expectEqualStrings("\t", source[at.offset..at.end()]);
}

test "a line of jsx text is checked" {
    const source = "function view() {\n    return (\n        <p>\n          Some text\n" ++
        "        </p>\n    );\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 4, 1 }});
}

test "an asm operand list keeps the two column indent zig fmt writes" {
    const formatted = "pub fn syscall0(number: usize) usize {\n" ++
        "    return asm volatile (\"ecall\"\n" ++
        "        : [ret] \"={x10}\" (-> usize),\n" ++
        "        : [number] \"{x17}\" (number),\n" ++
        "        : .{\n" ++
        "          .memory = true,\n" ++
        "          .x1 = true,\n" ++
        "        });\n" ++
        "}\n";

    const nested = "pub fn nested(flag: bool) usize {\n" ++
        "    if (flag) {\n" ++
        "        return asm volatile (\"ecall\"\n" ++
        "            : [ret] \"={x10}\" (-> usize),\n" ++
        "            : [number] \"{x17}\" (@as(usize, 1)),\n" ++
        "            : .{\n" ++
        "              .memory = true,\n" ++
        "              .x1 = true,\n" ++
        "            });\n" ++
        "    }\n" ++
        "    return 0;\n" ++
        "}\n";

    const clobbers = "pub fn clobbers_only() void {\n" ++
        "    asm volatile (\"nop\" ::: .{\n" ++
        "            .memory = true,\n" ++
        "            .x1 = true,\n" ++
        "        });\n" ++
        "}\n";

    const odd = "pub fn syscall0(number: usize) usize {\n" ++
        "    return asm volatile (\"ecall\"\n" ++
        "        : [ret] \"={x10}\" (-> usize),\n" ++
        "        : [number] \"{x17}\" (number),\n" ++
        "        : .{\n" ++
        "           .memory = true,\n" ++
        "        });\n" ++
        "}\n";

    const literal = "const clobbers = .{\n  .memory = true,\n};\n";

    try testing.expect_quiet(@This(), .zig, formatted);
    try testing.expect_quiet(@This(), .zig, nested);
    try testing.expect_quiet(@This(), .zig, clobbers);

    try testing.expect_findings(@This(), .zig, odd, &.{
        "the line indents 11 columns, which is not a multiple of 2",
    });

    try testing.expect_findings(@This(), .zig, literal, &.{
        "the line indents 2 columns, which is not a multiple of 4",
    });
}

test "a misindented line holding a string or trailing comment still reports" {
    const python = "def f():\n  x = \"a\"\n  return 1  # The count.\n";
    const tabbed = "def f():\n\treturn \"a\"\n";
    const zig = "fn f() []const u8 {\n  return \"a\";\n}\n";
    const continuation = "def f():\n    x = (\n      \"part\"\n    )\n    return x\n";
    const comment = "def f():\n  # Note.\n    return 1\n";

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 2, 1 }, .{ 3, 1 } });
    try testing.expect_anchors(@This(), .python, tabbed, &.{.{ 2, 1 }});
    try testing.expect_anchors(@This(), .zig, zig, &.{.{ 2, 1 }});
    try testing.expect_quiet(@This(), .python, continuation);
    try testing.expect_quiet(@This(), .python, comment);
}

test "alignment under an opener counts characters rather than bytes" {
    const aligned = "\xc3\xa4\xc3\xa4 = foo(a,\n         b)\n";
    const shifted = "\xc3\xa4\xc3\xa4 = foo(a,\n           b)\n";

    try testing.expect_quiet(@This(), .python, aligned);

    try testing.expect_findings(@This(), .python, shifted, &.{
        "the line indents 11 columns, which is not a multiple of 4",
    });
}

test "a starred argument in python is checked like any other line" {
    const call = "x = foo(\n   *a,\n)\n";
    const signature = "def f(\n   *args,\n):\n    pass\n";

    try testing.expect_anchors(@This(), .python, call, &.{.{ 2, 1 }});
    try testing.expect_anchors(@This(), .python, signature, &.{.{ 2, 1 }});
}

test "a python line aligned under the first item after a backslash is a continuation" {
    const with_two = "def run():\n    with open(a) as first, \\\n" ++
        "         open(b) as second:\n        use(first, second)\n";

    const with_three = "def run():\n    with open(a) as first, \\\n" ++
        "         open(b) as second, \\\n         open(c) as third:\n" ++
        "        use(first, second, third)\n";

    const async_with = "async def run():\n    async with take(a) as first, \\\n" ++
        "               take(b) as second:\n        use(first, second)\n";

    const condition = "def run(first, second):\n    if first and \\\n" ++
        "       second:\n        return 1\n    return 0\n";

    const returned = "def run(first, second):\n    return first and \\\n" ++
        "           second\n";

    const asserted = "def run(first, second):\n    assert first and \\\n" ++
        "           second\n";

    const imported = "from shop import first, \\\n                 second\n";

    const assigned = "def run(first, second):\n    total = first + \\\n" ++
        "            second\n    return total\n";

    const misindented = "def run():\n    with open(a) as first, \\\n" ++
        "   open(b) as second:\n        use(first, second)\n";

    const short = "def run(first, second):\n    if first and \\\n" ++
        "      second:\n        return 1\n    return 0\n";

    const bare_opener = "def run():\n    with \\\n         open(a) as first:\n" ++
        "        use(first)\n";

    const comment_backslash = "def run():\n    # with open(a) \\\n   work()\n";

    const for_in = "def run(path):\n    for entry in listdir(path) + \\\n" ++
        "                 listdir(path):\n        use(entry)\n";

    const async_for_in = "async def run(path):\n    async for entry in first(path) + \\\n" ++
        "                       second(path):\n        use(entry)\n";

    const yield_from = "def run(first, second):\n    yield from first + \\\n" ++
        "               second\n";

    const for_misaligned = "def run(path):\n    for entry in listdir(path) + \\\n" ++
        "              listdir(path):\n        use(entry)\n";

    try testing.expect_quiet(@This(), .python, with_two);
    try testing.expect_quiet(@This(), .python, with_three);
    try testing.expect_quiet(@This(), .python, async_with);
    try testing.expect_quiet(@This(), .python, condition);
    try testing.expect_quiet(@This(), .python, returned);
    try testing.expect_quiet(@This(), .python, asserted);
    try testing.expect_quiet(@This(), .python, imported);
    try testing.expect_quiet(@This(), .python, assigned);
    try testing.expect_quiet(@This(), .python, for_in);
    try testing.expect_quiet(@This(), .python, async_for_in);
    try testing.expect_quiet(@This(), .python, yield_from);
    try testing.expect_anchors(@This(), .python, misindented, &.{.{ 3, 1 }});
    try testing.expect_anchors(@This(), .python, short, &.{.{ 3, 1 }});
    try testing.expect_anchors(@This(), .python, bare_opener, &.{.{ 3, 1 }});
    try testing.expect_anchors(@This(), .python, comment_backslash, &.{.{ 3, 1 }});
    try testing.expect_anchors(@This(), .python, for_misaligned, &.{.{ 3, 1 }});
}

test "a line opening with a javascript regex literal is checked" {
    const spaced = "export function f(x) {\n    return x &&\n      /a/.test(x);\n}\n";
    const tabbed = "export const patterns = [\n\t/^node:/u,\n];\n";

    try testing.expect_anchors(@This(), .javascript, spaced, &.{.{ 3, 1 }});
    try testing.expect_anchors(@This(), .javascript, tabbed, &.{.{ 2, 1 }});
}

test "a line opening with a template substitution closing brace is checked" {
    const two_spaces = "export function f(v) {\n    return `a${\n        v\n  }b`;\n}\n";
    const six_spaces = "export function f(v) {\n    return `a${\n        v\n" ++
        "      } optional.`;\n}\n";
    const tabbed = "export function f(v) {\n    return `a${\n        v\n\t}b`;\n}\n";
    const aligned_call = "export function f(foo, v) {\n    return foo(`a${\n" ++
        "        v\n    }b`,\n               v);\n}\n";

    try testing.expect_anchors(@This(), .javascript, two_spaces, &.{.{ 4, 1 }});
    try testing.expect_anchors(@This(), .javascript, six_spaces, &.{.{ 4, 1 }});
    try testing.expect_anchors(@This(), .javascript, tabbed, &.{.{ 4, 1 }});
    try testing.expect_quiet(@This(), .javascript, aligned_call);
}

test "odinfmt header alignment after tabs stays quiet while misalignments report" {
    const if_header = "package p\n\nf :: proc() {\n" ++
        "\tif x, ok := maybe();\n" ++
        "\t   ok && x > 0 {\n" ++
        "\t\twork(x)\n" ++
        "\t} else if y > 0 &&\n" ++
        "\t   z > 0 {\n" ++
        "\t\twork(y)\n" ++
        "\t}\n" ++
        "}\n";

    const if_call = "package p\n\nf :: proc() {\n" ++
        "\tif (format_message(\n" ++
        "\t\t\t   first,\n" ++
        "\t\t\t   second,\n" ++
        "\t\t   ) !=\n" ++
        "\t\t   0) {\n" ++
        "\t\twork()\n" ++
        "\t}\n" ++
        "}\n";

    const case_list = "package p\n\nf :: proc(x: int) {\n" ++
        "\tswitch x {\n" ++
        "\tcase 1,\n" ++
        "\t     2,\n" ++
        "\t     3:\n" ++
        "\t\twork()\n" ++
        "\t}\n" ++
        "}\n";

    const for_header = "package p\n\nf :: proc(n: int) {\n" ++
        "\tfor i := 0;\n" ++
        "\t    i < n;\n" ++
        "\t    i += 1 {\n" ++
        "\t\twork(i)\n" ++
        "\t}\n" ++
        "}\n";

    const wrong_spaces = "package p\n\nf :: proc() {\n" ++
        "\tif x, ok := maybe();\n" ++
        "\t  ok && x > 0 {\n" ++
        "\t\twork(x)\n" ++
        "\t}\n" ++
        "}\n";

    const body_spaces = "package p\n\nf :: proc() {\n" ++
        "\tif true {\n" ++
        "\t\t   work()\n" ++
        "\t}\n" ++
        "}\n";

    const case_body_spaces = "package p\n\nf :: proc(x: int) {\n" ++
        "\tswitch x {\n" ++
        "\tcase 1:\n" ++
        "\t\t     work()\n" ++
        "\t}\n" ++
        "}\n";

    const spaces_only = "package p\n\nf :: proc() {\n" ++
        "    if a &&\n" ++
        "       b {\n" ++
        "        work()\n" ++
        "    }\n" ++
        "}\n";

    const mixed_tab_after_space = "package p\n\nf :: proc() {\n" ++
        "\tif a &&\n" ++
        "\t \t  b {\n" ++
        "\t\twork()\n" ++
        "\t}\n" ++
        "}\n";

    const go_if = "package p\n\nfunc f() {\n" ++
        "\tif a &&\n" ++
        "\t   b {\n" ++
        "\t\twork()\n" ++
        "\t}\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .odin, if_header);
    try testing.expect_quiet(@This(), .odin, if_call);
    try testing.expect_quiet(@This(), .odin, case_list);
    try testing.expect_quiet(@This(), .odin, for_header);
    try testing.expect_anchors(@This(), .odin, wrong_spaces, &.{.{ 5, 1 }});
    try testing.expect_anchors(@This(), .odin, body_spaces, &.{.{ 5, 1 }});
    try testing.expect_anchors(@This(), .odin, case_body_spaces, &.{.{ 6, 1 }});
    try testing.expect_anchors(
        @This(),
        .odin,
        spaces_only,
        &.{ .{ 4, 1 }, .{ 5, 1 }, .{ 6, 1 }, .{ 7, 1 } },
    );
    try testing.expect_anchors(@This(), .odin, mixed_tab_after_space, &.{.{ 5, 1 }});
    try testing.expect_anchors(@This(), .go, go_if, &.{.{ 5, 1 }});
}

test "TIGER-707 a line aligned under the first item of a match or a case is a continuation" {
    const quiet = [_][]const u8{
        "def run(first, second):\n    match first, \\\n          second:\n" ++
            "        case 1, 2:\n            pass\n",
        "def run(value):\n    match value:\n        case 1, \\\n             2:\n" ++
            "            pass\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    try testing.expect_anchors(
        @This(),
        .python,
        "def run(match, first, second):\n    match(first), \\\n          second\n",
        &.{.{ 3, 1 }},
    );

    try testing.expect_anchors(
        @This(),
        .python,
        "def run(value):\n    match value:\n        case 1, \\\n           2:\n" ++
            "            pass\n",
        &.{.{ 4, 1 }},
    );
}
