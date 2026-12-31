const std = @import("std");
const assert = std.debug.assert;
const Docstring = @This();

end: u32,
joined: bool,
text: []const u8,

const Reader = struct {
    closed: bool = false,
    continued: bool = false,
    depth: u32 = 0,
    index: u32,
    nested: bool = false,
    piece_count: u32 = 0,
    source: []const u8,
    storage: *Storage,
    text_length: u32 = 0,

    fn byte_at(reader: *const Reader, index: u32) u8 {
        assert(reader.source.len <= std.math.maxInt(u32));

        if (index >= reader.source.len) return 0;
        return reader.source[index];
    }

    fn piece(reader: *Reader) bool {
        assert(reader.index < reader.source.len);

        if (reader.closed) return false;

        if (std.mem.findScalar(u8, prefixes, reader.byte_at(reader.index)) != null) {
            reader.index += 1;
        }

        const quote = reader.byte_at(reader.index);
        if (std.mem.findScalar(u8, quotes, quote) == null) return false;

        const triple = reader.byte_at(reader.index + 1) == quote and
            reader.byte_at(reader.index + 2) == quote;

        const width: u32 = if (triple) 3 else 1;
        const start = reader.index + width;
        const end = reader.piece_end(&.{ .quote = quote, .start = start, .triple = triple }) orelse
            return false;

        assert(end >= start);

        reader.keep(reader.source[start..end]);

        reader.index = end + width;
        reader.piece_count += 1;

        return true;
    }

    fn piece_end(reader: *const Reader, options: *const struct {
        quote: u8,
        start: u32,
        triple: bool,
    }) ?u32 {
        assert(options.start > 0);
        assert(std.mem.findScalar(u8, quotes, options.quote) != null);

        var index = options.start;

        for (0..reader.source.len + 1) |_| {
            if (index >= reader.source.len) return null;

            const byte = reader.source[index];

            if (byte == '\\') {
                index += 2;

                continue;
            }

            if (byte == '\n') {
                if (!options.triple) return null;
            }

            if (byte == options.quote) {
                assert(index >= options.start);

                if (!options.triple) return index;

                if (reader.byte_at(index + 1) == byte) {
                    if (reader.byte_at(index + 2) == byte) return index;
                }
            }

            index += 1;
        }

        return null;
    }

    fn keep(reader: *Reader, text: []const u8) void {
        assert(reader.text_length <= text_bytes_max);
        assert(text.len <= reader.source.len);

        const room = text_bytes_max - reader.text_length;
        const length: u32 = @min(room, @as(u32, @intCast(text.len)));

        @memcpy(reader.storage[reader.text_length..][0..length], text[0..length]);

        reader.text_length += length;

        assert(reader.text_length <= text_bytes_max);
    }

    fn line_skip(reader: *Reader) void {
        assert(reader.index <= reader.source.len);

        const rest = reader.source[reader.index..];
        const length = std.mem.findScalar(u8, rest, '\n') orelse rest.len;

        reader.index += @intCast(length);

        assert(reader.index <= reader.source.len);
    }

    fn step(reader: *Reader) Step {
        assert(reader.index < reader.source.len);
        assert(reader.source.len <= std.math.maxInt(u32));

        switch (reader.source[reader.index]) {
            ' ', '\t', '\r', '\x0c' => reader.index += 1,
            '\\' => return reader.step_continuation(),
            '\n', ';' => |byte| {
                if (reader.depth == 0) return .done;
                if (byte == ';') return .refused;

                reader.index += 1;
            },
            '#' => {
                if (reader.depth == 0) return .done;

                reader.line_skip();
            },
            '(' => {
                if (reader.closed) return .refused;
                if (reader.piece_count > 0) return .refused;

                reader.depth += 1;
                reader.index += 1;
                reader.nested = true;
            },
            ')' => {
                if (reader.depth == 0) return .refused;
                if (reader.piece_count == 0) return .refused;

                reader.closed = true;
                reader.depth -= 1;
                reader.index += 1;
            },
            else => if (!reader.piece()) return .refused,
        }

        return .more;
    }

    fn step_continuation(reader: *Reader) Step {
        assert(reader.index < reader.source.len);
        assert(reader.source[reader.index] == '\\');

        reader.index += 1;

        if (reader.byte_at(reader.index) == '\r') reader.index += 1;
        if (reader.byte_at(reader.index) != '\n') return .refused;

        reader.continued = true;
        reader.index += 1;

        return .more;
    }
};

const Step = enum {
    done,
    more,
    refused,
};

pub const Storage = [text_bytes_max]u8;
const prefixes = "RUru";
const quotes = "\"'";
const text_bytes_max: u32 = 4_096;

pub fn read(source: []const u8, start: u32, storage: *Storage) ?Docstring {
    assert(source.len <= std.math.maxInt(u32));
    assert(start <= source.len);

    var reader: Reader = .{ .index = start, .source = source, .storage = storage };

    for (0..source.len + 1) |_| {
        if (reader.index >= source.len) break;

        switch (reader.step()) {
            .done => break,
            .more => {},
            .refused => return null,
        }
    }

    if (reader.depth > 0) return null;
    if (reader.piece_count == 0) return null;

    reader.line_skip();

    return .{
        .end = reader.index,
        .joined = reader.nested or reader.continued or reader.piece_count > 1,
        .text = storage[0..reader.text_length],
    };
}

fn expect_text(source: []const u8, expected: ?[]const u8) !void {
    assert(source.len > 0);
    assert(source.len <= std.math.maxInt(u32));
    if (expected) |text| assert(text.len <= source.len);

    var storage: Storage = undefined;

    const found = read(source, 0, &storage) orelse {
        try std.testing.expectEqual(@as(?[]const u8, null), expected);

        return;
    };

    try std.testing.expectEqualStrings(expected.?, found.text);
}

test "TIGER-816 a docstring is read as python reads it" {
    try expect_text("\"One.\"\nx = 1\n", "One.");
    try expect_text("\"One \" \"two.\"\n", "One two.");
    try expect_text("(\"One.\")\n", "One.");
    try expect_text("((\n    # Why.\n    \"One \"\n    r'two.'\n))\n", "One two.");
    try expect_text("\"One.\" \\\n\nx = 1\n", "One.");
    try expect_text("\"One \" \\\n    \"two.\"\n", "One two.");
    try expect_text("\"\"\"One\ntwo.\"\"\"; x = 1\n", "One\ntwo.");
    try expect_text("u\"One.\" # Why.\n", "One.");
    try expect_text("\"One \\\" two.\"", "One \\\" two.");
}

test "TIGER-816 a statement that computes or holds other literals is no docstring" {
    try expect_text("\"One \" + name\n", null);
    try expect_text("(\"One.\",)\n", null);
    try expect_text("(\"One.\").strip()\n", null);
    try expect_text("(\"One\") \"two\"\n", null);
    try expect_text("()\n", null);
    try expect_text("b\"One.\"\n", null);
    try expect_text("f\"One.\"\n", null);
    try expect_text("\"One.\" f\"two\"\n", null);
    try expect_text("ur\"One.\"\n", null);
    try expect_text("\"One.\n", null);
    try expect_text("(\"One.\"\n", null);
    try expect_text("\"One.\" \\ x\n", null);
    try expect_text("x = 1\n", null);
}
