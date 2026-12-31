const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const support = @import("../support.zig");
const literal_positions = @import("literal_positions.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const JavascriptKind = scylla.javascript.Kind;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;

const Columns = struct {
    columns: u32,
    over: ?u32,
};

const Word = struct {
    end: u32,
    start: u32,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Hard limit all line lengths, without exception, to at most 100 columns " ++
                "for a good typographic \"measure\". Use it up. Never go beyond. [...] just " ++
                "enough to fit two copies of the code side-by-side on a screen.\"",
        },
    },
    .code = "TS012",
    .default_on = true,
    .description = "A line fits in 100 columns, so two files sit side by side without wrapping.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "line-too-long",
    .severity = .warning,
    .summary = "A line must fit within `line_length_max`",
    .url = "",
};

pub fn run(context: *const Context, sink: *Sink) void {
    const allowed = context.settings.thresholds.line_length_max;

    assert(allowed > 0);

    for (0..context.line_count()) |line_index| {
        const line: u32 = @intCast(line_index);
        const span = context.line_span(line);
        const text = context.line_text(line);
        if (fits_bytewise(text, allowed)) continue;

        const measured = columns_of(text, allowed);
        const start = measured.over orelse continue;

        if (unwrappable_word(context, span, allowed)) |word| {
            report_unwrappable(context, sink, span, text, word, .{
                .allowed = allowed,
                .columns = measured.columns,
            });

            continue;
        }

        assert(start < text.len);

        const at: Span = .{
            .offset = span.offset + start,
            .length = @intCast(text.len - start),
        };

        sink.report_formatted(at, "the line is {d} columns, over the {d} column limit", .{
            measured.columns,
            allowed,
        });
    }
}

fn report_unwrappable(
    context: *const Context,
    sink: *Sink,
    span: Span,
    text: []const u8,
    word: Word,
    options: struct { allowed: u32, columns: u32 },
) void {
    assert(span.length > 0);
    assert(options.allowed < options.columns);
    assert(word.start < word.end);
    assert(word.end <= text.len);

    const before = scan.trim_ascii(text[0..word.start]);
    const after = scan.trim_ascii(text[word.end..]);
    const at: Span = .{ .offset = span.offset + word.start, .length = word.end - word.start };
    const alone = before.len + after.len == 0;

    if (alone) {
        if (!is_splittable_string(context, at)) {
            sink.report_formatted(
                at,
                "the line is {d} columns, over the {d} column limit, and its one token cannot " ++
                    "be wrapped",
                .{ options.columns, options.allowed },
            );

            return;
        }
    }

    const width = column_width(text[word.start..word.end]);
    const indent = scan.indent_width(text);

    assert(indent +| width > options.allowed);

    const guidance = unwrappable_guidance(context, at, .{
        .allowed = options.allowed,
        .width = width,
    });

    sink.report_formatted(
        at,
        "the line is {d} columns, over the {d} column limit, and its {s} token cannot " ++
            "be wrapped; {s}",
        .{ options.columns, options.allowed, if (alone) "one" else "widest", guidance },
    );
}

fn unwrappable_guidance(
    context: *const Context,
    span: Span,
    options: struct { allowed: u32, width: u32 },
) []const u8 {
    assert(span.length > 0);
    assert(options.allowed > 0);
    assert(options.width > 0);

    const too_long = options.width > options.allowed;

    if (is_splittable_string(context, span)) {
        if (joins_python_parts(context, span)) {
            if (too_long) {
                return "the string is too long for any line, split it into concatenated parts";
            }

            return "the string cannot fit at this indentation, split it into concatenated parts";
        }

        if (too_long) return "it is too long for any line, split the string across lines";
        return "it cannot fit at this indentation, split the string across lines";
    }

    if (too_long) return "it is too long for any line";
    return "it cannot fit at this indentation";
}

fn column_width(text: []const u8) u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var columns: u32 = 0;

    for (text) |byte| {
        if (byte & 0xc0 != 0x80) columns += 1;
    }

    assert(columns <= text.len);

    return columns;
}

fn is_splittable_string(context: *const Context, span: Span) bool {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    const index = string_token_in(context, span) orelse return false;
    const token = context.tokens[index];

    assert(token.kind == .string);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return !literal_positions.admits_one_literal(context, index),
    }

    const exact = token.exact_kind(JavascriptKind) orelse return true;

    return switch (exact) {
        .jsx_chars, .jsx_entity, .regex => false,
        else => !literal_positions.admits_one_literal(context, index),
    };
}

fn joins_python_parts(context: *const Context, span: Span) bool {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    if (context.front.language != .python) return false;

    const index = string_token_in(context, span) orelse return false;

    return !literal_positions.is_a_docstring(context, index);
}

fn string_token_in(context: *const Context, span: Span) ?u32 {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    const tokens = context.tokens;
    const index = context.lexer_index_from(span.offset);

    assert(index <= tokens.len);

    if (index > 0) {
        const previous = tokens[index - 1];

        if (previous.kind == .string) {
            if (previous.offset < span.offset) {
                if (previous.end() > span.offset) return index - 1;
            }
        }
    }

    if (index >= tokens.len) return null;

    const token = tokens[index];

    if (token.kind == .string) {
        if (token.offset <= span.offset) {
            if (token.end() > span.offset) return index;
        }
    }

    return null;
}

fn is_jsx_text(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    const exact = token.exact_kind(JavascriptKind) orelse return false;

    return exact == .jsx_chars or exact == .jsx_entity;
}

fn is_substitution_end(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .string) return false;

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    return token.exact_kind(JavascriptKind) == .brace_close;
}

fn is_substitution_start(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    return token.exact_kind(JavascriptKind) == .substitution_start;
}

fn single_line_string_end(context: *const Context, line: Span, byte_offset: u32) ?u32 {
    assert(byte_offset >= line.offset);
    assert(byte_offset < line.end());

    const index = context.lexer_index_from(byte_offset);
    if (index >= context.tokens.len) return null;

    const token = context.tokens[index];
    if (token.offset != byte_offset) return null;
    if (token.kind != .string) return null;
    if (token.length == 0) return null;
    if (token.end() > line.end()) return null;
    if (is_jsx_text(context, token)) return null;
    return token.end();
}

fn columns_of(text: []const u8, allowed: u32) Columns {
    assert(text.len <= std.math.maxInt(u32));

    var columns: u32 = 0;
    var over: ?u32 = null;

    for (text, 0..) |byte, offset| {
        columns = support.column_after(columns, byte);

        if (over == null) {
            if (columns > allowed) over = @intCast(offset);
        }
    }

    if (over) |start| assert(start < text.len);

    return .{ .columns = columns, .over = over };
}

fn fits_bytewise(text: []const u8, allowed: u32) bool {
    assert(allowed > 0);

    if (text.len > allowed) return false;

    assert(text.len <= allowed);

    return std.mem.findScalar(u8, text, '\t') == null;
}

fn unwrappable_word(context: *const Context, line: Span, allowed: u32) ?Word {
    assert(line.end() <= context.source.len);
    assert(allowed > 0);

    const text = context.span_text(line);

    assert(text.len <= std.math.maxInt(u32));

    const indent = scan.indent_width(text);
    const length: u32 = @intCast(text.len);
    var offset: u32 = 0;

    for (0..length + 1) |_| {
        if (offset >= length) break;

        const start = scan.whitespace_end(text, offset);
        var columns: u32 = 0;

        offset = start;

        while (offset < length) {
            if (single_line_string_end(context, line, line.offset + offset)) |token_end| {
                const relative = token_end - line.offset;

                assert(relative > offset);
                assert(relative <= length);

                columns += column_width(text[offset..relative]);
                offset = relative;

                continue;
            }

            if (scan.is_ascii_whitespace(text[offset])) break;
            if (text[offset] & 0xc0 != 0x80) columns += 1;

            offset += 1;
        }

        assert(offset >= start);

        if (indent + columns <= allowed) continue;
        if (offset == start) continue;

        const word: Span = .{ .offset = line.offset + start, .length = offset - start };
        const room = allowed - @min(indent, allowed);
        const part = unbreakable_part(context, word, room) orelse continue;

        assert(part.offset >= line.offset);

        return .{ .end = part.end() - line.offset, .start = part.offset - line.offset };
    }

    return null;
}

fn unbreakable_part(context: *const Context, word: Span, room: u32) ?Span {
    assert(word.length > 0);
    assert(word.end() <= context.source.len);

    const first = context.lexer_index_from(word.offset);
    var start = word.offset;

    for (context.tokens[first..], first..) |token, index| {
        if (token.end() > word.end()) break;

        const position = break_position(context, @intCast(index)) orelse continue;

        assert(position >= start);

        if (wider_than(context, room, .{ .end = position, .start = start })) |part| return part;

        start = position;
    }

    return wider_than(context, room, .{ .end = word.end(), .start = start });
}

fn break_position(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.comma)) return token.end();
    if (token.opens_a_group_or_block()) return token.end();
    if (token.closes_a_group_or_block()) return token.offset;
    if (is_substitution_end(context, token)) return token.offset;
    if (is_substitution_start(context, token)) return token.end();
    if (!continues_a_chain(context, index)) return null;

    return token.offset;
}

fn continues_a_chain(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.end() <= context.source.len);

    if (!token.is_punctuation(.dot)) return false;
    if (token.length != 1) return false;
    if (index == 0) return false;

    switch (context.front.language) {
        .css, .markup => return false,
        else => {},
    }

    const before = context.tokens[index - 1];

    if (!before.ends_a_value()) {
        if (!ends_a_postfix(context, index - 1)) return false;
    }

    return switch (context.front.language) {
        .javascript, .typescript => true,
        else => !context.inside(.import, token.offset),
    };
}

fn ends_a_postfix(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    if (std.mem.eql(u8, text, ".*")) return true;
    return std.mem.eql(u8, text, "?");
}

fn wider_than(
    context: *const Context,
    room: u32,
    options: struct { end: u32, start: u32 },
) ?Span {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);

    var columns: u32 = 0;

    for (context.source[options.start..options.end]) |byte| {
        if (byte & 0xc0 != 0x80) columns += 1;
    }

    if (columns <= room) return null;
    return .{ .offset = options.start, .length = options.end - options.start };
}

fn filler(gpa: std.mem.Allocator, options: struct { count: u32, each: u32 }) ![]u8 {
    assert(options.count > 0);
    assert(options.each > 0);

    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);

    for (0..options.count) |index| {
        if (index > 0) try line.append(gpa, ' ');

        try line.appendNTimes(gpa, 'b', options.each);
    }

    return line.toOwnedSlice(gpa);
}

fn long_comment(gpa: std.mem.Allocator, newline: []const u8) ![]u8 {
    assert(newline.len > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.print(gpa, "fn f() {{{s}    let value = 1; // ", .{newline});

    for (0..25) |_| try source.appendSlice(gpa, "word ");

    try source.print(gpa, "{s}}}{s}", .{ newline, newline });

    return source.toOwnedSlice(gpa);
}

test "a long line is reported with its width" {
    const source = try long_comment(std.testing.allocator, "\n");
    defer std.testing.allocator.free(source);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "147 columns") != null);
}

test "a line at the limit is quiet under crlf" {
    const gpa = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);

    try body.appendSlice(gpa, "fn f() {\r\n    let value = 1; // ");

    const start = std.mem.findScalar(u8, body.items, '\n').? + 1;

    while (body.items.len - start < 100) try body.append(gpa, 'x');

    try body.appendSlice(gpa, "\r\n}\r\n");
    try testing.expect_quiet(@This(), .rust, body.items);
}

test "a long line under crlf reports the same width as under lf" {
    const gpa = std.testing.allocator;
    const unix = try long_comment(gpa, "\n");
    defer gpa.free(unix);

    const windows = try long_comment(gpa, "\r\n");
    defer gpa.free(windows);

    var unix_findings = try testing.analyze(@This(), .rust, unix);
    defer unix_findings.deinit();

    var windows_findings = try testing.analyze(@This(), .rust, windows);
    defer windows_findings.deinit();

    try std.testing.expectEqual(unix_findings.count(), windows_findings.count());

    for (0..unix_findings.count()) |index| {
        const unix_message = unix_findings.message(@intCast(index));

        try std.testing.expectEqualStrings(unix_message, windows_findings.message(@intCast(index)));
    }
}

test "a short line is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    let value = 1;\n}\n");
}

test "a two byte character is one column" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, "fn helper() {\n    // ");

    for (0..30) |_| try source.appendSlice(gpa, "\u{e9}\u{e9}\u{e9}\u{e9} ");

    try source.appendSlice(gpa, ".\n}\n");

    var findings = try testing.analyze(@This(), .rust, source.items);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "158 columns") != null);
}

test "wrappability counts characters not bytes" {
    const gpa = std.testing.allocator;
    const words = try filler(gpa, .{ .count = 12, .each = 4 });
    defer gpa.free(words);

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, "fn helper() {\n    // ");

    for (0..60) |_| try source.appendSlice(gpa, "\u{e9}");

    try source.print(gpa, " {s}.\n}}\n", .{words});

    var findings = try testing.analyze(@This(), .rust, source.items);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a line with no wrappable word is reported at the word" {
    const gpa = std.testing.allocator;
    const word: [110]u8 = @splat('a');
    const source = try gpa.print("fn helper() {{\n    let x = {s};\n}}\n", .{&word});
    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "cannot be wrapped") != null);
    try std.testing.expectEqual(@as(u32, 111), findings.span(0).length);
}

test "a call chain without spaces wraps at its brackets" {
    const chain = "def check(selector, element, fixture):\n" ++
        "    expect(selector.element_found_from_selector(element.child)).to_equal(" ++
        "fixture.query_selector(element.parent))\n";

    var findings = try testing.analyze(@This(), .python, chain);
    defer findings.deinit();

    try std.testing.expectEqual(1, findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "over the 100 column") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(0), "cannot be wrapped") == null);
}

test "a long string inside a call is the token that cannot be wrapped" {
    const gpa = std.testing.allocator;
    const word: [98]u8 = @splat('a');
    const source = try gpa.print("def load(path):\n    decode(path,\"{s}\",1)\n", .{&word});
    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    const expected = std.mem.findScalar(u8, source, '"').?;

    try std.testing.expectEqual(1, findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "widest token cannot") != null);
    try std.testing.expectEqual(expected, findings.span(0).offset);
}

test "a tab counts to the next tab stop" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, "package main\n\nfunc f() {\n\t\t");
    try source.appendNTimes(gpa, 'x', 93);
    try source.appendSlice(gpa, "\n}\n");

    var findings = try testing.analyze(@This(), .go, source.items);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "101 columns") != null);
}

test "a word that reaches the limit exactly is still wrappable" {
    const gpa = std.testing.allocator;
    const word: [96]u8 = @splat('a');
    const source = try gpa.print("fn helper() {{\n    {s} bb;\n}}\n", .{&word});
    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a line of only whitespace is still wrappable" {
    const gpa = std.testing.allocator;
    const blank: [105]u8 = @splat(' ');
    const source = try gpa.print("fn helper() {{\n{s}\n    let a = 1;\n}}\n", .{&blank});
    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "105 columns") != null);
}

test "a zig multiline string counts its indent and marker toward the limit" {
    const gpa = std.testing.allocator;
    const within = try filler(gpa, .{ .count = 18, .each = 4 });
    defer gpa.free(within);

    const quiet_source = try gpa.print(
        "fn helper() void {{\n    const a =\n        \\\\{s}\n    ;\n}}\n",
        .{within},
    );

    defer gpa.free(quiet_source);

    try testing.expect_quiet(@This(), .zig, quiet_source);

    const over = try filler(gpa, .{ .count = 20, .each = 4 });
    defer gpa.free(over);

    const over_source = try gpa.print(
        "fn helper() void {{\n    const a =\n        \\\\{s}\n    ;\n}}\n",
        .{over},
    );

    defer gpa.free(over_source);

    var over_findings = try testing.analyze(@This(), .zig, over_source);
    defer over_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), over_findings.count());
    try std.testing.expect(std.mem.find(u8, over_findings.message(0), "109 columns") != null);

    const wide = try filler(gpa, .{ .count = 25, .each = 4 });
    defer gpa.free(wide);

    const wide_source = try gpa.print(
        "fn helper() void {{\n    const a =\n        \\\\{s}\n    ;\n}}\n",
        .{wide},
    );

    defer gpa.free(wide_source);

    var wide_findings = try testing.analyze(@This(), .zig, wide_source);
    defer wide_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), wide_findings.count());
    try std.testing.expect(std.mem.find(u8, wide_findings.message(0), "134 columns") != null);
}

test "a dotted chain wraps at its dots outside an import" {
    const python = "def run(self):\n" ++
        "    return self.component.component.component.component.component." ++
        "component.component.component.component()\n";

    var python_findings = try testing.analyze(@This(), .python, python);
    defer python_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), python_findings.count());
    try std.testing.expect(
        std.mem.find(u8, python_findings.message(0), "cannot be wrapped") == null,
    );

    const zig = "fn run(self: anytype) void {\n" ++
        "    self.component.component.component.component.component." ++
        "component.component.component.component();\n}\n";

    var zig_findings = try testing.analyze(@This(), .zig, zig);
    defer zig_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), zig_findings.count());
    try std.testing.expect(
        std.mem.find(u8, zig_findings.message(0), "cannot be wrapped") == null,
    );

    const imported = "from package_one.package_two.package_three.package_four." ++
        "package_five.package_six.package_seven.package_eight import item\n";

    var import_findings = try testing.analyze(@This(), .python, imported);
    defer import_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), import_findings.count());
    try std.testing.expect(
        std.mem.find(u8, import_findings.message(0), "cannot be wrapped") != null,
    );
}

test "a trailing directive suppresses its own line" {
    const source = "x = 1  # tigerstyle-ignore: TS012\ny = 2\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a token wider than the limit on its own does not ask to move it" {
    const gpa = std.testing.allocator;
    const body: [120]u8 = @splat('a');
    const python_string = try gpa.print("x = \"{s}\"\n", .{&body});
    defer gpa.free(python_string);

    var string_findings = try testing.analyze(@This(), .python, python_string);
    defer string_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), string_findings.count());
    try std.testing.expect(
        std.mem.find(u8, string_findings.message(0), "too long for any line") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, string_findings.message(0), "move the token") == null,
    );

    const python_name = try gpa.print("x = {s}\n", .{&body});
    defer gpa.free(python_name);

    var name_findings = try testing.analyze(@This(), .python, python_name);
    defer name_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), name_findings.count());
    try std.testing.expect(
        std.mem.find(u8, name_findings.message(0), "too long for any line") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, name_findings.message(0), "move the token") == null,
    );

    const indented_body: [96]u8 = @splat('a');
    const indented = try gpa.print("def run():\n    return \"{s}\"\n", .{&indented_body});
    defer gpa.free(indented);

    var indented_findings = try testing.analyze(@This(), .python, indented);
    defer indented_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), indented_findings.count());
    try std.testing.expect(
        std.mem.find(
            u8,
            indented_findings.message(0),
            "the string cannot fit at this indentation, split it into concatenated parts",
        ) != null,
    );
    try std.testing.expect(
        std.mem.find(u8, indented_findings.message(0), "move the token") == null,
    );
}

test "a string or template with spaces is unwrappable while jsx text wraps at spaces" {
    const string_prose = "export const s = \"Lorem ipsum dolor sit amet consectetur adipiscing " ++
        "elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua\";\n";

    var string_findings = try testing.analyze(@This(), .javascript, string_prose);
    defer string_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), string_findings.count());
    try std.testing.expect(
        std.mem.find(u8, string_findings.message(0), "split the string across lines") != null,
    );
    try std.testing.expectEqual(
        std.mem.findScalar(u8, string_prose, '"').?,
        string_findings.span(0).offset,
    );

    const template_prose = "export const t = `Lorem ipsum dolor sit amet consectetur adipiscing " ++
        "elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua`;\n";

    var template_findings = try testing.analyze(@This(), .javascript, template_prose);
    defer template_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), template_findings.count());
    try std.testing.expect(
        std.mem.find(u8, template_findings.message(0), "split the string across lines") != null,
    );

    const template_tail = "export const t = `errors[${n}] should be an object when " ++
        "'assertionOptions.requireMessage' is 'messageId' or 'assertionOptions.requireLocation' " ++
        "is true.`;\n";

    var tail_findings = try testing.analyze(@This(), .javascript, template_tail);
    defer tail_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), tail_findings.count());
    try std.testing.expect(
        std.mem.find(u8, tail_findings.message(0), "split the string across lines") != null,
    );

    const jsx_prose = "export function A() {\n    return (\n        <p>\n            " ++
        "Lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor " ++
        "incididunt ut labore et dolore magna aliqua\n        </p>\n    );\n}\n";

    var jsx_findings = try testing.analyze(@This(), .javascript, jsx_prose);
    defer jsx_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), jsx_findings.count());
    try std.testing.expect(std.mem.find(u8, jsx_findings.message(0), "cannot be wrapped") == null);
}

test "a regex literal and a javascript module specifier do not advise splitting the string" {
    const gpa = std.testing.allocator;
    const body: [110]u8 = @splat('a');
    const regex_source = try gpa.print("export const r = /{s}/;\n", .{&body});
    defer gpa.free(regex_source);

    const import_source = try gpa.print("import x from \"./{s}.js\";\nexport {{ x }};\n", .{&body});
    defer gpa.free(import_source);

    const export_source = try gpa.print("export {{ x }} from \"./{s}.js\";\n", .{&body});
    defer gpa.free(export_source);

    const import_type_source = try gpa.print(
        "export type T = import(\"./{s}\").Thing;\n",
        .{&body},
    );

    defer gpa.free(import_type_source);

    const cases = [_]struct { language: scylla.Language, source: []const u8 }{
        .{ .language = .javascript, .source = regex_source },
        .{ .language = .javascript, .source = import_source },
        .{ .language = .javascript, .source = export_source },
        .{ .language = .typescript, .source = import_type_source },
    };

    for (cases) |case| {
        var findings = try testing.analyze(@This(), case.language, case.source);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
        try std.testing.expect(
            std.mem.find(u8, findings.message(0), "too long for any line") != null,
        );
        try std.testing.expect(std.mem.find(u8, findings.message(0), "split the string") == null);
    }
}

test "an unwrappable token exceeding room at its indentation anchors at the token" {
    const gpa = std.testing.allocator;
    const body: [95]u8 = @splat('a');
    const source = try gpa.print("export function f() {{\n    return \"{s}\";\n}}\n", .{&body});
    defer gpa.free(source);

    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expectEqual(
        std.mem.findScalar(u8, source, '"').?,
        findings.span(0).offset,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            findings.message(0),
            "it cannot fit at this indentation, split the string across lines",
        ) != null,
    );
}

test "a token wider than the remaining room never advises moving it to its own line" {
    const gpa = std.testing.allocator;
    const call_body: [93]u8 = @splat('a');
    const py_call = try gpa.print("def f(x):\n    if x:\n        call(\"{s}\")\n", .{&call_body});
    defer gpa.free(py_call);

    var py_findings = try testing.analyze(@This(), .python, py_call);
    defer py_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), py_findings.count());
    try std.testing.expect(
        std.mem.find(
            u8,
            py_findings.message(0),
            "the string cannot fit at this indentation, split it into concatenated parts",
        ) != null,
    );
    try std.testing.expect(std.mem.find(u8, py_findings.message(0), "move the token") == null);

    const zig_url = "pub const T = opaque {\n" ++
        "    /// https://docs.oracle.com/en/java/javase/17/docs/specs/jni/functions.html" ++
        "#interface-function-table.\n};\n";

    var zig_findings = try testing.analyze(@This(), .zig, zig_url);
    defer zig_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), zig_findings.count());
    try std.testing.expect(
        std.mem.find(u8, zig_findings.message(0), "it cannot fit at this indentation") != null,
    );
    try std.testing.expect(std.mem.find(u8, zig_findings.message(0), "split") == null);

    const py_url = "def f():\n    if True:\n" ++
        "        # https://github.com/dask/dask/blob/" ++
        "484fc3f1136827308db133cd256ba74df7a38d8c/dask/base.py#L1312\n        return 1\n";

    var url_findings = try testing.analyze(@This(), .python, py_url);
    defer url_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), url_findings.count());
    try std.testing.expect(
        std.mem.find(u8, url_findings.message(0), "it cannot fit at this indentation") != null,
    );
    try std.testing.expect(std.mem.find(u8, url_findings.message(0), "move the token") == null);

    const fit_body: [90]u8 = @splat('a');
    const py_fits = try gpa.print("def f(x):\n    if x:\n        call(\"{s}\")\n", .{&fit_body});
    defer gpa.free(py_fits);

    var fit_findings = try testing.analyze(@This(), .python, py_fits);
    defer fit_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), fit_findings.count());
    try std.testing.expect(std.mem.find(u8, fit_findings.message(0), "cannot be wrapped") == null);
}

test {
    _ = @import("literal_positions_test.zig");
}
