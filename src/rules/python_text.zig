const std = @import("std");
const assert = std.debug.assert;
pub const ByteRange = struct { end: u32, start: u32 };
pub const LogicalLine = struct { end: u32, indent: u32, start: u32 };

pub const PyLines = struct {
    offset: u32,
    source: []const u8,

    pub fn init(source: []const u8) PyLines {
        assert(source.len <= std.math.maxInt(u32));

        return .{ .offset = 0, .source = source };
    }

    pub fn next(lines: *PyLines) ?LogicalLine {
        const source = lines.source;

        assert(lines.offset <= source.len);
        assert(source.len <= std.math.maxInt(u32));

        for (0..source.len + 1) |_| {
            if (lines.offset >= source.len) return null;

            var indent: u32 = 0;

            for (0..source.len - lines.offset) |_| {
                switch (source[lines.offset]) {
                    ' ' => indent += 1,
                    '\t' => indent = (indent + 8) & ~@as(u32, 7),
                    else => break,
                }

                lines.offset += 1;
            }

            if (lines.offset >= source.len) return null;

            switch (source[lines.offset]) {
                '\n', '\r' => {
                    lines.skip_line_break();

                    continue;
                },
                '#' => {
                    lines.skip_comment();

                    continue;
                },
                else => {},
            }

            const start = lines.offset;
            const end = lines.scan_logical_end();

            assert(start <= end);

            return .{ .end = end, .indent = indent, .start = start };
        }

        return null;
    }

    fn skip_line_break(lines: *PyLines) void {
        const source = lines.source;

        assert(lines.offset < source.len);

        if (source[lines.offset] == '\r') {
            lines.offset += 1;

            if (lines.offset < source.len) {
                if (source[lines.offset] == '\n') lines.offset += 1;
            }

            return;
        }

        assert(source[lines.offset] == '\n');

        lines.offset += 1;
    }

    fn skip_comment(lines: *PyLines) void {
        const source = lines.source;

        assert(lines.offset < source.len);
        assert(source[lines.offset] == '#');

        for (0..source.len - lines.offset) |_| {
            if (is_line_break(source[lines.offset])) break;

            lines.offset += 1;
        }

        if (lines.offset < source.len) lines.skip_line_break();
    }

    fn scan_logical_end(lines: *PyLines) u32 {
        const source = lines.source;
        var depth: u32 = 0;

        assert(lines.offset < source.len);

        for (0..source.len - lines.offset + 1) |_| {
            if (lines.offset >= source.len) return lines.offset;

            switch (source[lines.offset]) {
                '"', '\'' => lines.offset = python_string_end(source, lines.offset),
                '#' => {
                    const line_end = lines.offset;

                    lines.skip_comment();

                    if (depth == 0) return line_end;
                },
                '\\' => {
                    lines.offset += 1;

                    if (lines.offset < source.len) {
                        if (is_line_break(source[lines.offset])) lines.skip_line_break();
                    }
                },
                '\n', '\r' => {
                    const line_end = lines.offset;

                    lines.skip_line_break();

                    if (depth == 0) return line_end;
                },
                '(', '[', '{' => {
                    depth += 1;
                    lines.offset += 1;
                },
                ')', ']', '}' => {
                    depth -|= 1;
                    lines.offset += 1;
                },
                else => lines.offset += 1,
            }
        }

        assert(lines.offset <= source.len);

        return lines.offset;
    }
};

pub const PyTokenKind = enum {
    brace_close,
    brace_open,
    bracket_close,
    bracket_open,
    colon,
    comma,
    dot,
    eof,
    equal,
    identifier,
    number,
    other,
    paren_close,
    paren_open,
    semicolon,
    star,
    string,
};

pub const PyToken = struct {
    end: u32,
    kind: PyTokenKind,
    start: u32,

    pub fn is_word(
        token: PyToken,
        options: *const struct { source: []const u8, word: []const u8 },
    ) bool {
        assert(token.end <= options.source.len);
        assert(options.word.len > 0);

        if (token.kind != .identifier) return false;
        return std.mem.eql(u8, token.text(options.source), options.word);
    }

    pub fn text(token: PyToken, source: []const u8) []const u8 {
        assert(token.start <= token.end);
        assert(token.end <= source.len);

        return source[token.start..token.end];
    }
};

pub const PyLexer = struct {
    end: u32,
    offset: u32,
    source: []const u8,

    pub fn init(source: []const u8, range: ByteRange) PyLexer {
        assert(range.start <= range.end);
        assert(range.end <= source.len);

        return .{ .end = range.end, .offset = range.start, .source = source };
    }

    pub fn has_tokens(source: []const u8, range: ByteRange) bool {
        assert(range.start <= range.end);
        assert(range.end <= source.len);

        var lexer = init(source, range);

        return lexer.next().kind != .eof;
    }

    pub fn next(lexer: *PyLexer) PyToken {
        assert(lexer.offset <= lexer.end);
        assert(lexer.end <= lexer.source.len);

        for (0..lexer.end - lexer.offset) |_| {
            switch (lexer.source[lexer.offset]) {
                '#' => {
                    for (0..lexer.end - lexer.offset) |_| {
                        if (is_line_break(lexer.source[lexer.offset])) break;

                        lexer.offset += 1;
                    }
                },
                ' ', '\t', '\n', '\r', '\\' => lexer.offset += 1,
                else => break,
            }
        }

        if (lexer.offset >= lexer.end) {
            return .{ .end = lexer.end, .kind = .eof, .start = lexer.end };
        }

        const start = lexer.offset;
        const byte = lexer.source[start];

        if (is_quote(byte)) {
            lexer.offset = @min(python_string_end(lexer.source, start), lexer.end);

            return .{ .end = lexer.offset, .kind = .string, .start = start };
        }

        if (is_identifier_start(byte)) return lexer.read_identifier_or_string(start);
        if (std.ascii.isDigit(byte)) return lexer.read_number(start);
        return lexer.read_punctuation(start);
    }

    fn read_identifier_or_string(lexer: *PyLexer, start: u32) PyToken {
        assert(start < lexer.end);
        assert(is_identifier_start(lexer.source[start]));

        lexer.offset += 1;

        for (0..lexer.end - lexer.offset) |_| {
            if (!is_identifier_continue(lexer.source[lexer.offset])) break;

            lexer.offset += 1;
        }

        if (lexer.offset < lexer.end) {
            if (is_quote(lexer.source[lexer.offset])) {
                if (is_string_prefix(lexer.source[start..lexer.offset])) {
                    lexer.offset = @min(python_string_end(lexer.source, lexer.offset), lexer.end);

                    return .{ .end = lexer.offset, .kind = .string, .start = start };
                }
            }
        }

        return .{ .end = lexer.offset, .kind = .identifier, .start = start };
    }

    fn read_number(lexer: *PyLexer, start: u32) PyToken {
        assert(start < lexer.end);
        assert(std.ascii.isDigit(lexer.source[start]));

        lexer.offset += 1;

        for (0..lexer.end - lexer.offset) |_| {
            const byte = lexer.source[lexer.offset];

            switch (byte) {
                '_', '.' => {},
                else => if (!std.ascii.isAlphanumeric(byte)) break,
            }

            lexer.offset += 1;
        }

        return .{ .end = lexer.offset, .kind = .number, .start = start };
    }

    fn read_punctuation(lexer: *PyLexer, start: u32) PyToken {
        assert(start < lexer.end);
        assert(lexer.end <= lexer.source.len);

        const byte = lexer.source[start];

        if (start + 1 < lexer.end) {
            if (lexer.source[start + 1] == '=') {
                switch (byte) {
                    ':', '=' => {
                        lexer.offset = start + 2;

                        return .{ .end = lexer.offset, .kind = .other, .start = start };
                    },
                    else => {},
                }
            }
        }

        lexer.offset = start + 1;

        const kind: PyTokenKind = switch (byte) {
            '(' => .paren_open,
            ')' => .paren_close,
            '[' => .bracket_open,
            ']' => .bracket_close,
            '{' => .brace_open,
            '}' => .brace_close,
            ':' => .colon,
            ',' => .comma,
            '.' => .dot,
            '=' => .equal,
            ';' => .semicolon,
            '*' => .star,
            else => .other,
        };

        return .{ .end = lexer.offset, .kind = kind, .start = start };
    }
};

pub fn find_top_level_py_token(source: []const u8, range: ByteRange, target: PyTokenKind) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    var depth: u32 = 0;

    for (0..range.end - range.start + 1) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return null;

        if (depth == 0) {
            if (token.kind == target) return token.start;
        }

        switch (token.kind) {
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close, .paren_close => depth -|= 1,
            else => {},
        }
    }

    return null;
}

fn python_string_end(source: []const u8, start: u32) u32 {
    assert(start < source.len);
    assert(source[start] == '"' or source[start] == '\'');

    const quote = source[start];
    const is_triple = is_triple_quote_at(source, start, quote);
    const limit: u32 = @intCast(source.len);
    var cursor: u32 = start + if (is_triple) @as(u32, 3) else @as(u32, 1);

    for (0..source.len - start) |_| {
        if (cursor >= limit) break;

        const byte = source[cursor];

        if (byte == '\\') {
            cursor = @min(cursor +| 2, limit);

            continue;
        }

        if (is_triple) {
            if (is_triple_quote_at(source, cursor, quote)) {
                cursor += 3;

                break;
            }
        } else {
            if (byte == quote) {
                cursor += 1;

                break;
            }

            if (is_line_break(byte)) break;
        }

        cursor += 1;
    }

    return @min(cursor, limit);
}

fn is_triple_quote_at(source: []const u8, offset: u32, quote: u8) bool {
    assert(offset < source.len);
    assert(is_quote(quote));

    if (offset + 2 >= source.len) return false;
    if (source[offset] != quote) return false;
    if (source[offset + 1] != quote) return false;
    return source[offset + 2] == quote;
}

pub fn is_line_break(byte: u8) bool {
    return byte == '\n' or byte == '\r';
}

pub fn is_quote(byte: u8) bool {
    return byte == '"' or byte == '\'';
}

fn is_identifier_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte >= 0x80;
}

pub fn is_identifier_continue(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

fn is_string_prefix(prefix: []const u8) bool {
    assert(prefix.len > 0);
    assert(prefix.len <= std.math.maxInt(u32));

    if (prefix.len > 2) return false;

    for (prefix) |byte| {
        switch (std.ascii.toLower(byte)) {
            'b', 'f', 'r', 't', 'u' => {},
            else => return false,
        }
    }

    return true;
}
