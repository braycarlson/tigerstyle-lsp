const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;

const Attribute = struct {
    ends_in_slash: bool,
    name: []const u8,
};

const Grammar = enum { html, xml };

const Scanner = struct {
    attribute_count: u32 = 0,
    attributes: [attribute_max][]const u8 = undefined,
    depth: u32 = 0,
    grammar: Grammar,
    index: u32 = 0,
    open: [depth_max][]const u8 = undefined,
    text: []const u8,

    fn accept(scanner: *Scanner, byte: u8) bool {
        assert(scanner.index <= scanner.text.len);

        if (scanner.peek() != byte) return false;

        scanner.index += 1;

        return true;
    }

    fn attribute(scanner: *Scanner) ?Attribute {
        assert(scanner.index < scanner.text.len);

        const name = switch (scanner.grammar) {
            .html => scanner.word(is_attribute_byte),
            .xml => scanner.name_xml(),
        };

        if (name.len == 0) return null;

        const end = scanner.index;

        scanner.skip_spaces();

        if (!scanner.accept('=')) {
            if (scanner.grammar == .xml) return null;

            scanner.index = end;

            return .{ .ends_in_slash = false, .name = name };
        }

        scanner.skip_spaces();

        const quote = scanner.peek() orelse return null;

        if (std.mem.findScalar(u8, "\"'", quote) != null) {
            scanner.index += 1;

            const rest = scanner.text[scanner.index..];
            const length = std.mem.findScalar(u8, rest, quote) orelse return null;

            if (scanner.grammar == .xml) {
                if (!is_text_xml(rest[0..length])) return null;
            }

            scanner.index += @intCast(length + 1);

            return .{ .ends_in_slash = false, .name = name };
        }

        if (scanner.grammar == .xml) return null;

        const value = scanner.word(is_unquoted_byte);
        if (value.len == 0) return null;
        return .{ .ends_in_slash = value[value.len - 1] == '/', .name = name };
    }

    fn close(scanner: *Scanner) bool {
        assert(scanner.index < scanner.text.len);
        assert(scanner.depth <= depth_max);

        const name = switch (scanner.grammar) {
            .html => scanner.word(is_tag_byte),
            .xml => scanner.name_xml(),
        };

        if (name.len == 0) return false;

        scanner.skip_spaces();

        if (!scanner.accept('>')) return false;

        for (0..depth_max) |_| {
            if (scanner.depth == 0) return false;

            scanner.depth -= 1;

            if (scanner.names_match(&.{ .left = scanner.open[scanner.depth], .right = name })) {
                return true;
            }

            if (scanner.grammar == .xml) return false;
        }

        return false;
    }

    fn name_xml(scanner: *Scanner) []const u8 {
        assert(scanner.grammar == .xml);
        assert(scanner.index <= scanner.text.len);

        const first = scanner.peek() orelse return "";
        if (std.ascii.isAlphabetic(first)) return scanner.word(is_name_byte);
        return if (first == '_') scanner.word(is_name_byte) else "";
    }

    fn names_match(
        scanner: *const Scanner,
        pair: *const struct { left: []const u8, right: []const u8 },
    ) bool {
        assert(pair.left.len > 0);
        assert(pair.right.len > 0);

        return switch (scanner.grammar) {
            .html => std.ascii.eqlIgnoreCase(pair.left, pair.right),
            .xml => std.mem.eql(u8, pair.left, pair.right),
        };
    }

    fn open_tag(scanner: *Scanner) bool {
        assert(scanner.index < scanner.text.len);
        assert(scanner.depth <= depth_max);

        const name = switch (scanner.grammar) {
            .html => scanner.word(is_tag_byte),
            .xml => scanner.name_xml(),
        };

        if (name.len == 0) return false;

        if (scanner.grammar == .html) {
            if (is_listed(&raw_text_elements, name)) return false;
        }

        scanner.attribute_count = 0;

        for (0..attribute_max + 1) |_| {
            const before = scanner.index;

            scanner.skip_spaces();

            const byte = scanner.peek() orelse return false;
            if (byte == '>') return scanner.push_after(name);

            if (byte == '/') {
                scanner.index += 1;

                return scanner.accept('>');
            }

            if (scanner.index == before) return false;

            const held = scanner.attribute() orelse return false;
            if (held.ends_in_slash) return false;
            if (!scanner.remember(held.name)) return false;
        }

        return false;
    }

    fn peek(scanner: *const Scanner) ?u8 {
        assert(scanner.index <= scanner.text.len);
        assert(scanner.text.len <= std.math.maxInt(u32));

        return if (scanner.index < scanner.text.len) scanner.text[scanner.index] else null;
    }

    fn push_after(scanner: *Scanner, name: []const u8) bool {
        assert(name.len > 0);
        assert(scanner.peek() == '>');

        scanner.index += 1;

        if (scanner.grammar == .html) {
            if (is_listed(&void_elements, name)) return true;
        }

        if (scanner.depth == depth_max) return false;

        scanner.open[scanner.depth] = name;
        scanner.depth += 1;

        return true;
    }

    fn remember(scanner: *Scanner, name: []const u8) bool {
        assert(name.len > 0);
        assert(scanner.attribute_count <= attribute_max);

        if (scanner.grammar == .html) return true;
        if (scanner.attribute_count == attribute_max) return false;

        for (scanner.attributes[0..scanner.attribute_count]) |held| {
            if (std.mem.eql(u8, held, name)) return false;
        }

        scanner.attributes[scanner.attribute_count] = name;
        scanner.attribute_count += 1;

        return true;
    }

    fn skip_spaces(scanner: *Scanner) void {
        assert(scanner.index <= scanner.text.len);

        _ = scanner.word(is_space);

        assert(scanner.index <= scanner.text.len);
    }

    fn word(scanner: *Scanner, comptime admits: fn (u8) bool) []const u8 {
        assert(scanner.index <= scanner.text.len);

        const start = scanner.index;

        for (scanner.text[start..]) |byte| {
            if (!admits(byte)) break;

            scanner.index += 1;
        }

        return scanner.text[start..scanner.index];
    }
};

const attribute_max: u32 = 32;
const depth_max: u32 = 32;
const entity_names = [_][]const u8{ "amp", "apos", "gt", "lt", "quot" };
const raw_text_elements = [_][]const u8{
    "iframe",
    "noembed",
    "noframes",
    "noscript",
    "plaintext",
    "script",
    "style",
    "textarea",
    "title",
    "xmp",
};

const void_elements = [_][]const u8{
    "area",
    "base",
    "br",
    "col",
    "embed",
    "frame",
    "hr",
    "img",
    "input",
    "link",
    "meta",
    "param",
    "source",
    "spacer",
    "track",
    "wbr",
};

pub fn parses_as_html(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var scanner: Scanner = .{ .grammar = .html, .text = text };

    for (0..text.len + 1) |_| {
        const at = std.mem.findScalarPos(u8, text, scanner.index, '<') orelse return true;

        scanner.index = @intCast(at + 1);

        const byte = scanner.peek() orelse return true;

        if (byte == '/') {
            scanner.index += 1;

            const first = scanner.peek() orelse return false;
            if (!std.ascii.isAlphabetic(first)) return false;
            if (!scanner.close()) return false;
        } else if (std.ascii.isAlphabetic(byte)) {
            if (!scanner.open_tag()) return false;
        } else {
            if (std.mem.findScalar(u8, "!?", byte) != null) return false;
        }
    }

    return false;
}

pub fn parses_as_xml(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const held = scan.trim_ascii(text);
    var scanner: Scanner = .{ .grammar = .xml, .text = held };

    for (0..held.len + 1) |_| {
        const start = scanner.index;
        const at = std.mem.findScalarPos(u8, held, start, '<') orelse held.len;
        if (!is_text_xml(held[start..at])) return false;
        if (std.mem.find(u8, held[start..at], "]]>") != null) return false;
        if (at == held.len) return scanner.depth == 0;

        scanner.index = @intCast(at + 1);

        const byte = scanner.peek() orelse return false;

        if (byte == '/') {
            scanner.index += 1;

            if (scanner.peek() == null) return false;
            if (!scanner.close()) return false;
        } else {
            if (!scanner.open_tag()) return false;
        }
    }

    return false;
}

fn is_attribute_byte(byte: u8) bool {
    return switch (byte) {
        '-', '.', ':', '_' => true,
        else => std.ascii.isAlphanumeric(byte),
    };
}

fn is_listed(names: []const []const u8, name: []const u8) bool {
    assert(names.len > 0);
    assert(name.len > 0);

    for (names) |held| {
        if (std.ascii.eqlIgnoreCase(held, name)) return true;
    }

    return false;
}

fn is_name_byte(byte: u8) bool {
    return switch (byte) {
        '-', '.', '_' => true,
        else => std.ascii.isAlphanumeric(byte),
    };
}

fn is_space(byte: u8) bool {
    return switch (byte) {
        '\t', '\n', '\r', ' ' => true,
        else => false,
    };
}

fn is_tag_byte(byte: u8) bool {
    return byte == '-' or std.ascii.isAlphanumeric(byte);
}

fn is_text_xml(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var index: usize = 0;

    for (0..text.len + 1) |_| {
        if (index >= text.len) return true;

        const byte = text[index];

        index += 1;

        if (byte == '<') return false;
        if (std.ascii.isControl(byte)) {
            if (!is_space(byte)) return false;
        }

        if (byte != '&') continue;

        const end = std.mem.findScalarPos(u8, text, index, ';') orelse return false;
        if (!scan.word_in(&entity_names, text[index..end])) return false;

        index = end + 1;
    }

    return false;
}

fn is_unquoted_byte(byte: u8) bool {
    return switch (byte) {
        '-', '.', '/', ':', '_', '#', '%' => true,
        else => std.ascii.isAlphanumeric(byte),
    };
}

test "html parses as django reads it" {
    const accepted = [_][]const u8{
        "",
        "<A></a>",
        "<br>",
        "<div><p>a</div>",
        "<input disabled value=a type='text'>",
        "<p>",
        "<p/>",
        "a < b",
    };

    const refused = [_][]const u8{
        "</br>",
        "</p>",
        "<!-- a -->",
        "<a href=b/>",
        "<p",
        "<p></div>",
        "<script></p></script>",
    };

    for (accepted) |text| try std.testing.expect(parses_as_html(text));
    for (refused) |text| try std.testing.expect(!parses_as_html(text));
}

test "xml parses as minidom reads it" {
    const accepted = [_][]const u8{
        "",
        "<a b='1' c=\"2\"/>",
        "<a/><b>&amp;</b>",
        "<a><b></b ></a>",
        " a > b ",
    };

    const refused = [_][]const u8{
        "<1a/>",
        "<a b=1/>",
        "<a b='<'/>",
        "<a b='1'c='2'/>",
        "<a x='1' x='2'/>",
        "<a>",
        "<a>&</a>",
        "<a>&nbsp;</a>",
        "<a>]]></a>",
        "<a></A>",
        "<p:a/>",
    };

    for (accepted) |text| try std.testing.expect(parses_as_xml(text));
    for (refused) |text| try std.testing.expect(!parses_as_xml(text));
}
