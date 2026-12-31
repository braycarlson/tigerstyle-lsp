const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Language = scylla.Language;

pub const Operator = enum {
    equal,
    greater,
    greater_equal,
    less,
    less_equal,
    not_equal,

    fn holds(operator: Operator, order: std.math.Order) bool {
        assert(@backingInt(operator) <= @backingInt(Operator.not_equal));

        const held = switch (operator) {
            .equal => order == .eq,
            .greater => order == .gt,
            .greater_equal => order != .lt,
            .less => order == .lt,
            .less_equal => order != .gt,
            .not_equal => order != .eq,
        };

        if (operator == .equal) assert(held == (order == .eq));

        return held;
    }
};

pub const Comparison = struct {
    language: Language,
    left: Value,
    operator: Operator,
    right: Value,
    strict: bool,
};

pub const Value = union(enum) {
    boolean: bool,
    float: f64,
    integer: i128,
    null_value,
    string: Text,
    undefined_value,
};

const TextKind = enum {
    bytes,
    characters,
};

const DecodeError = error{Undecided};
const ReadError = error{ Exhausted, Undecided };

pub const Text = struct {
    body: []const u8,
    kind: TextKind,
    language: Language,
    raw: bool,

    pub fn init(language: Language, literal: []const u8) ?Text {
        assert(literal.len > 0);
        assert(literal.len <= std.math.maxInt(u32));

        return switch (language) {
            .javascript, .typescript => plain(language, literal),
            .go, .odin => if (literal[0] == '`')
                delimited(language, literal, '`')
            else
                plain(language, literal),
            .python => python_text(literal),
            .rust => rust_text(literal),
            .css, .markup, .zig => null,
        };
    }

    pub fn template(language: Language, body: []const u8) Text {
        assert(language == .javascript or language == .typescript);
        assert(body.len <= std.math.maxInt(u32));

        return .{ .body = body, .kind = .characters, .language = language, .raw = false };
    }

    fn equal(pair: struct { left: *const Text, right: *const Text }) ?bool {
        assert(pair.left.language == pair.right.language);
        assert(pair.left.body.len <= std.math.maxInt(u32));

        if (pair.left.kind != pair.right.kind) return false;

        var left_reader: TextReader = .{ .text = pair.left };
        var right_reader: TextReader = .{ .text = pair.right };
        const byte_count_max = pair.left.body.len * scalar_bytes_max + 1;

        for (0..byte_count_max) |_| {
            const left_byte = left_reader.next() catch |failure| switch (failure) {
                error.Exhausted => return right_reader.ends(),
                error.Undecided => return null,
            };

            const right_byte = right_reader.next() catch |failure| switch (failure) {
                error.Exhausted => return false,
                error.Undecided => return null,
            };

            if (left_byte != right_byte) return false;
        }

        return null;
    }
};

const TextReader = struct {
    cursor: u32 = 0,
    pending: [scalar_bytes_max]u8 = undefined,
    pending_count: u32 = 0,
    pending_index: u32 = 0,
    text: *const Text,

    fn ends(reader: *TextReader) ?bool {
        assert(reader.cursor <= reader.text.body.len);
        assert(reader.pending_index <= reader.pending_count);

        _ = reader.next() catch |failure| switch (failure) {
            error.Exhausted => return true,
            error.Undecided => return null,
        };

        return false;
    }

    fn next(reader: *TextReader) ReadError!u8 {
        const body = reader.text.body;

        assert(reader.cursor <= body.len);
        assert(reader.pending_index <= reader.pending_count);

        for (0..body.len + 1) |_| {
            if (reader.pending_index < reader.pending_count) {
                const byte = reader.pending[reader.pending_index];

                reader.pending_index += 1;

                return byte;
            }

            if (reader.cursor == body.len) return error.Exhausted;

            const byte = body[reader.cursor];
            const is_plain = byte != '\\' or reader.text.raw;

            if (is_plain) {
                reader.cursor += 1;

                return byte;
            }

            try reader.escape_read();
        }

        return error.Undecided;
    }

    fn escape_read(reader: *TextReader) DecodeError!void {
        const body = reader.text.body;

        assert(reader.pending_index == reader.pending_count);
        assert(body[reader.cursor] == '\\');

        if (reader.cursor + 1 >= body.len) return error.Undecided;

        const letter = body[reader.cursor + 1];

        reader.pending_index = 0;
        reader.pending_count = 0;

        if (simple_escape(letter)) |byte| {
            reader.push(byte);
            reader.cursor += 2;

            return;
        }

        switch (letter) {
            '0'...'7' => try reader.octal_read(),
            'x' => try reader.hexadecimal_read(2),
            'u' => try reader.unicode_read(),
            'U' => try reader.hexadecimal_read(8),
            '\n' => {
                if (reader.text.language == .rust) return error.Undecided;

                reader.cursor += 2;
            },
            else => try reader.unknown_read(letter),
        }
    }

    fn unknown_read(reader: *TextReader, letter: u8) DecodeError!void {
        assert(reader.pending_count == 0);
        assert(simple_escape(letter) == null);

        if (letter == 'N') return error.Undecided;
        if (letter == '\r') return error.Undecided;
        if (letter >= 0x80) return error.Undecided;

        switch (reader.text.language) {
            .javascript, .typescript => reader.push(letter),
            .python => {
                reader.push('\\');
                reader.push(letter);
            },
            .css, .go, .markup, .odin, .rust, .zig => return error.Undecided,
        }

        reader.cursor += 2;
    }

    fn octal_read(reader: *TextReader) DecodeError!void {
        const body = reader.text.body;

        assert(body[reader.cursor] == '\\');
        assert(reader.pending_count == 0);

        var end = reader.cursor + 1;
        var value: u32 = 0;

        for (0..octal_digit_count_max) |_| {
            if (end >= body.len) break;
            if (body[end] < '0') break;
            if (body[end] > '7') break;

            value = value * 8 + (body[end] - '0');
            end += 1;
        }

        const digit_count = end - reader.cursor - 1;
        const is_null = digit_count == 1 and value == 0;

        switch (reader.text.language) {
            .go, .odin => if (digit_count != octal_digit_count_max) return error.Undecided,
            .javascript, .rust, .typescript => if (!is_null) return error.Undecided,
            .python => {},
            .css, .markup, .zig => return error.Undecided,
        }

        reader.cursor = end;

        return reader.code_push(value, true);
    }

    fn hexadecimal_read(reader: *TextReader, digit_count: u32) DecodeError!void {
        const body = reader.text.body;

        assert(body[reader.cursor] == '\\');
        assert(digit_count > 0);

        const start = reader.cursor + 2;
        if (start + digit_count > body.len) return error.Undecided;

        const digits = body[start .. start + digit_count];

        const value = std.fmt.parseInt(u32, digits, 16) catch |failure| switch (failure) {
            error.InvalidCharacter, error.Overflow => return error.Undecided,
        };

        reader.cursor = start + digit_count;

        return reader.code_push(value, digit_count == 2);
    }

    fn unicode_read(reader: *TextReader) DecodeError!void {
        const body = reader.text.body;

        assert(body[reader.cursor] == '\\');
        assert(body[reader.cursor + 1] == 'u');

        const open = reader.cursor + 2;
        if (open >= body.len) return error.Undecided;
        if (body[open] != '{') return reader.hexadecimal_read(4);

        const close = std.mem.findScalarPos(u8, body, open, '}') orelse return error.Undecided;

        const value = std.fmt.parseInt(u32, body[open + 1 .. close], 16) catch |failure| {
            switch (failure) {
                error.InvalidCharacter, error.Overflow => return error.Undecided,
            }
        };

        reader.cursor = @intCast(close + 1);

        return reader.code_push(value, false);
    }

    fn code_push(reader: *TextReader, value: u32, is_byte: bool) DecodeError!void {
        assert(reader.pending_count == 0);
        assert(reader.pending_index == 0);
        assert(value <= octal_value_max or !is_byte);

        if (is_byte) {
            const language = reader.text.language;
            const keeps_bytes = language == .go or language == .odin or reader.text.kind == .bytes;

            if (keeps_bytes) {
                if (value > std.math.maxInt(u8)) return error.Undecided;

                reader.push(@intCast(value));

                return;
            }
        }

        if (value > scalar_max) return error.Undecided;

        const scalar: u21 = @intCast(value);
        const width = std.unicode.utf8Encode(scalar, &reader.pending) catch |failure| {
            switch (failure) {
                error.CodepointTooLarge, error.Utf8CannotEncodeSurrogateHalf => {
                    return error.Undecided;
                },
            }
        };

        reader.pending_count = width;
    }

    fn push(reader: *TextReader, byte: u8) void {
        assert(reader.pending_count < scalar_bytes_max);
        assert(reader.pending_index == 0);

        reader.pending[reader.pending_count] = byte;
        reader.pending_count += 1;
    }
};

const float_integer_max: i128 = 1 << 53;
const octal_digit_count_max: u32 = 3;
const rust_suffixes = [_][]const u8{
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
const scalar_bytes_max: u32 = 4;
const octal_value_max: u32 = 0o777;
const scalar_max: u32 = 0x10ffff;
const value_tag_last = @backingInt(std.meta.Tag(Value).undefined_value);
const simple_escapes = "a\x07b\x08f\x0cn\nr\rt\tv\x0b\\\\''\"\"";

pub fn number(language: Language, literal: []const u8) ?Value {
    assert(literal.len > 0);
    assert(literal.len <= std.math.maxInt(u32));

    const text = without_suffix(language, literal);
    if (text.len == 0) return null;
    if (reads_as_octal(language, text)) return null;
    if (integer(text)) |held| return .{ .integer = held };

    const last = text[text.len - 1];
    if (last == 'i') return null;
    if (last == 'j') return null;
    if (last == 'J') return null;
    if (last == 'n') return null;

    const parsed = std.fmt.parseFloat(f64, text) catch |failure| switch (failure) {
        error.InvalidCharacter => return null,
    };

    if (!std.math.isFinite(parsed)) return null;
    return .{ .float = parsed };
}

fn reads_as_octal(language: Language, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (language != .go) {
        if (!is_script(language)) return false;
    }

    if (text.len < 2) return false;
    if (text[0] != '0') return false;

    for (text[1..]) |byte| {
        if (byte == '_') continue;
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

fn without_suffix(language: Language, literal: []const u8) []const u8 {
    assert(literal.len > 0);
    assert(literal.len <= std.math.maxInt(u32));

    if (language != .rust) return literal;

    const is_hexadecimal = std.mem.startsWith(u8, literal, "0x");

    for (rust_suffixes) |suffix| {
        if (is_hexadecimal) {
            if (suffix[0] == 'f') continue;
        }

        if (!std.mem.endsWith(u8, literal, suffix)) continue;
        return std.mem.trimEnd(u8, literal[0 .. literal.len - suffix.len], "_");
    }

    return literal;
}

fn integer(literal: []const u8) ?i128 {
    assert(literal.len > 0);
    assert(literal.len <= std.math.maxInt(u32));

    var digits = literal;
    if (digits[digits.len - 1] == 'n') digits = digits[0 .. digits.len - 1];
    if (digits.len == 0) return null;

    var base: u8 = 10;

    if (digits.len >= 2) {
        if (digits[0] == '0') {
            base = switch (digits[1]) {
                'b', 'B' => 2,
                'o', 'O' => 8,
                'x', 'X' => 16,
                else => 10,
            };

            if (base != 10) digits = digits[2..];
        }
    }

    var value: i128 = 0;
    var saw_digit = false;

    for (digits) |byte| {
        if (byte == '_') continue;

        const digit = std.fmt.charToDigit(byte, base) catch |failure| switch (failure) {
            error.InvalidCharacter => return null,
        };

        const shifted = std.math.mul(i128, value, base) catch |failure| switch (failure) {
            error.Overflow => return null,
        };

        value = std.math.add(i128, shifted, digit) catch |failure| switch (failure) {
            error.Overflow => return null,
        };

        saw_digit = true;
    }

    if (!saw_digit) return null;
    return value;
}

pub fn negated(value: *const Value) ?Value {
    assert(@backingInt(std.meta.activeTag(value.*)) <= value_tag_last);

    const held: Value = switch (value.*) {
        .float => |held| .{ .float = -held },
        .integer => |held| .{ .integer = -held },
        .boolean, .null_value, .string, .undefined_value => return null,
    };

    assert(std.meta.activeTag(held) == std.meta.activeTag(value.*));

    return held;
}

pub fn comparison_truth(comparison: *const Comparison) ?bool {
    assert(@backingInt(std.meta.activeTag(comparison.left)) <= value_tag_last);
    assert(@backingInt(std.meta.activeTag(comparison.right)) <= value_tag_last);

    const left_tag = std.meta.activeTag(comparison.left);
    const right_tag = std.meta.activeTag(comparison.right);

    if (left_tag == .string) {
        if (right_tag == .string) {
            const equal = Text.equal(.{
                .left = &comparison.left.string,
                .right = &comparison.right.string,
            }) orelse return null;

            return switch (comparison.operator) {
                .equal => equal,
                .not_equal => !equal,
                .greater, .greater_equal, .less, .less_equal => null,
            };
        }
    }

    if (left_tag == right_tag) {
        if (!is_numeric(left_tag)) {
            return switch (comparison.operator) {
                .equal => true,
                .not_equal => false,
                .greater, .greater_equal, .less, .less_equal => null,
            };
        }
    }

    if (numeric_order(comparison)) |order| return comparison.operator.holds(order);
    return mixed_truth(comparison);
}

fn is_numeric(tag: std.meta.Tag(Value)) bool {
    assert(@backingInt(tag) <= value_tag_last);

    return switch (tag) {
        .boolean, .float, .integer => true,
        .null_value, .string, .undefined_value => false,
    };
}

fn numeric_order(comparison: *const Comparison) ?std.math.Order {
    const left_tag = std.meta.activeTag(comparison.left);
    const right_tag = std.meta.activeTag(comparison.right);

    assert(@backingInt(left_tag) <= value_tag_last);
    assert(@backingInt(right_tag) <= value_tag_last);

    if (!is_numeric(left_tag)) return null;
    if (!is_numeric(right_tag)) return null;

    if ((left_tag == .boolean) != (right_tag == .boolean)) {
        if (!mixes_numbers(comparison.language)) return null;
        if (comparison.strict) return null;
    }

    if (comparison.strict) {
        if (comparison.language == .python) {
            if (left_tag != right_tag) return null;
        }
    }

    const left = integer_of(&comparison.left);
    const right = integer_of(&comparison.right);
    const is_exact = left != null and right != null;

    if (is_exact) {
        if (!is_script(comparison.language)) return std.math.order(left.?, right.?);

        const fits = @abs(left.?) <= float_integer_max and @abs(right.?) <= float_integer_max;
        if (fits) return std.math.order(left.?, right.?);
    }

    const left_float = float_of(&comparison.left) orelse return null;
    const right_float = float_of(&comparison.right) orelse return null;

    return std.math.order(left_float, right_float);
}

fn mixed_truth(comparison: *const Comparison) ?bool {
    const left_tag = std.meta.activeTag(comparison.left);
    const right_tag = std.meta.activeTag(comparison.right);

    assert(@backingInt(left_tag) <= value_tag_last);
    assert(@backingInt(right_tag) <= value_tag_last);

    if (comparison.operator != .equal) {
        if (comparison.operator != .not_equal) return null;
    }

    const differs = comparison.operator == .not_equal;
    if (comparison.language == .python) return differs;
    if (!is_script(comparison.language)) return null;
    if (comparison.strict) return differs;

    const left_absent = left_tag == .null_value or left_tag == .undefined_value;
    const right_absent = right_tag == .null_value or right_tag == .undefined_value;

    if (left_absent) {
        if (right_absent) return !differs;
    }

    if (left_absent) return differs;
    if (right_absent) return differs;
    return null;
}

fn is_script(language: Language) bool {
    assert(@typeInfo(Language).@"enum".field_names.len > 0);

    return language == .javascript or language == .typescript;
}

fn mixes_numbers(language: Language) bool {
    assert(@typeInfo(Language).@"enum".field_names.len > 0);

    return is_script(language) or language == .python;
}

fn integer_of(value: *const Value) ?i128 {
    assert(is_numeric(std.meta.activeTag(value.*)));

    return switch (value.*) {
        .boolean => |held| @intFromBool(held),
        .integer => |held| held,
        .float, .null_value, .string, .undefined_value => null,
    };
}

fn float_of(value: *const Value) ?f64 {
    assert(is_numeric(std.meta.activeTag(value.*)));

    return switch (value.*) {
        .boolean => |held| if (held) 1 else 0,
        .float => |held| held,
        .integer => |held| if (@abs(held) <= float_integer_max) @floatFromInt(held) else null,
        .null_value, .string, .undefined_value => null,
    };
}

fn simple_escape(letter: u8) ?u8 {
    assert(simple_escapes.len % 2 == 0);

    for (simple_escapes, 0..) |held, index| {
        if (index % 2 == 0) {
            if (held == letter) return simple_escapes[index + 1];
        }
    }

    return null;
}

fn plain(language: Language, literal: []const u8) ?Text {
    assert(literal.len > 0);
    assert(language != .zig);

    const quote = literal[0];

    if (quote != '"') {
        if (quote != '\'') return null;
    }

    if (literal.len < 2) return null;
    if (literal[literal.len - 1] != quote) return null;

    return .{
        .body = literal[1 .. literal.len - 1],
        .kind = .characters,
        .language = language,
        .raw = false,
    };
}

fn delimited(language: Language, literal: []const u8, quote: u8) ?Text {
    assert(literal[0] == quote);
    assert(language == .go or language == .odin);

    if (literal.len < 2) return null;
    if (literal[literal.len - 1] != quote) return null;

    return .{
        .body = literal[1 .. literal.len - 1],
        .kind = .characters,
        .language = language,
        .raw = true,
    };
}

fn python_text(literal: []const u8) ?Text {
    assert(literal.len > 0);
    assert(literal.len <= std.math.maxInt(u32));

    const shape = scylla.python.literal.shape_of(literal, 0) orelse return null;
    if (shape.prefix.format) return null;
    if (shape.prefix.template) return null;

    const body = literal[shape.content.offset..shape.content.end()];

    return .{
        .body = body,
        .kind = if (shape.prefix.bytes) .bytes else .characters,
        .language = .python,
        .raw = shape.prefix.raw,
    };
}

fn rust_text(literal: []const u8) ?Text {
    assert(literal.len > 0);
    assert(literal.len <= std.math.maxInt(u32));

    var held = literal;
    const is_bytes = held[0] == 'b';
    if (is_bytes) held = held[1..];

    const is_raw = held.len > 0 and held[0] == 'r';
    if (is_raw) held = held[1..];

    const inner = std.mem.trimStart(u8, held, "#");
    const mark_count = held.len - inner.len;

    if (mark_count > 0) {
        if (!is_raw) return null;
    }

    if (inner.len < mark_count + 2) return null;

    const quoted = inner[0 .. inner.len - mark_count];
    if (quoted[0] != '"') return null;
    if (quoted[quoted.len - 1] != '"') return null;

    return .{
        .body = quoted[1 .. quoted.len - 1],
        .kind = if (is_bytes) .bytes else .characters,
        .language = .rust,
        .raw = is_raw,
    };
}

fn literal_value(language: Language, literal: []const u8) ?Value {
    assert(literal.len > 0);
    assert(language != .markup);

    if (literal[0] >= '0') {
        if (literal[0] <= '9') return number(language, literal);
    }

    return .{ .string = Text.init(language, literal) orelse return null };
}

test "two literals compare by the value they hold and not by their spelling" {
    const cases = [_]Case{
        .{ .language = .python, .left = "\"x\"", .right = "'x'", .equal = true },
        .{ .language = .python, .left = "\"a\"", .right = "\"\\x61\"", .equal = true },
        .{ .language = .python, .left = "r\"\\n\"", .right = "\"\\\\n\"", .equal = true },
        .{ .language = .python, .left = "b\"x\"", .right = "\"x\"", .equal = false },
        .{ .language = .python, .left = "b\"\\xff\"", .right = "b\"\\377\"", .equal = true },
        .{ .language = .python, .left = "\"\\d\"", .right = "r\"\\d\"", .equal = true },
        .{ .language = .python, .left = "\"\\N{DASH}\"", .right = "\"-\"", .equal = null },
        .{ .language = .python, .left = "1", .right = "1.0", .equal = true },
        .{ .language = .python, .left = "0x10", .right = "1_6", .equal = true },
        .{ .language = .python, .left = "1", .right = "\"1\"", .equal = false },
        .{ .language = .javascript, .left = "\"\\d\"", .right = "'d'", .equal = true },
        .{ .language = .javascript, .left = "\"\\u{61}\"", .right = "'\\u0061'", .equal = true },
        .{ .language = .javascript, .left = "\"\\ud83d\"", .right = "'x'", .equal = null },
        .{ .language = .javascript, .left = "1", .right = "\"1\"", .equal = null },
        .{ .language = .javascript, .left = "1e3", .right = "1000", .equal = true },
        .{ .language = .go, .left = "`x`", .right = "\"x\"", .equal = true },
        .{ .language = .go, .left = "`\\x61`", .right = "\"\\x61\"", .equal = false },
        .{ .language = .go, .left = "\"\\u00ff\"", .right = "\"\\xff\"", .equal = false },
        .{ .language = .rust, .left = "r#\"x\"#", .right = "\"x\"", .equal = true },
        .{ .language = .rust, .left = "1u32", .right = "1", .equal = true },
    };

    for (cases) |case| {
        const left = literal_value(case.language, case.left).?;
        const right = literal_value(case.language, case.right).?;

        for ([_]Operator{ .equal, .not_equal }) |operator| {
            const forward: Comparison = .{
                .language = case.language,
                .left = left,
                .operator = operator,
                .right = right,
                .strict = false,
            };

            var backward = forward;

            backward.left = right;
            backward.right = left;

            const expected = if (case.equal) |held| held == (operator == .equal) else null;

            try std.testing.expectEqual(expected, comparison_truth(&forward));
            try std.testing.expectEqual(expected, comparison_truth(&backward));
        }
    }
}

const Case = struct {
    language: Language,
    left: []const u8,
    right: []const u8,
    equal: ?bool,
};

test "null and undefined are equal loosely and differ strictly" {
    const loose: Comparison = .{
        .language = .javascript,
        .left = .null_value,
        .operator = .equal,
        .right = .undefined_value,
        .strict = false,
    };

    var strict = loose;

    strict.strict = true;

    try std.testing.expectEqual(true, comparison_truth(&loose));
    try std.testing.expectEqual(false, comparison_truth(&strict));
}
