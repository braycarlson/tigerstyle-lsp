const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const Token = scylla.Token;

comment_last: ?u32,
is_trailing: bool,
line_last: u32,
mention: Mention,

const GoDirectives = @This();
const Mention = enum { in_prose, leads_a_line, none };

pub const unread: GoDirectives = .{
    .comment_last = null,
    .is_trailing = false,
    .line_last = 0,
    .mention = .none,
};

const blanks = " \t\r";
const golangci_marker = "nolint";
const golangci_opener_bytes = "/ ";
const gosec_marker = "//gosec:disable";
const gosec_tag = "#nosec";
const gosec_tag_bytes: u32 = gosec_tag.len;
const line_opener = "//";
const revive_marker = "revive:disable";
const revive_modifiers = [_][]const u8{ "-line", "-next-line" };
const staticcheck_commands = [_][]const u8{ "file-ignore", "ignore" };
const staticcheck_marker = "//lint:";
const tool_words = [_][]const u8{ "export ", "extern ", "line " };

pub fn opener_of(directives: *GoDirectives, context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.front.language == .go);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(token.kind == .comment);

    directives.follow(context, index);

    const tagged = directives.tag_opener(text);
    if (!std.mem.startsWith(u8, text, line_opener)) return tagged;
    if (tagged != null) return 0;
    return if (silences_a_checker(std.mem.trimEnd(u8, text, "\r"))) 0 else null;
}

fn follow(directives: *GoDirectives, context: *const Context, index: u32) void {
    assert(index < context.tokens.len);

    const first = if (directives.comment_last) |held| held + 1 else 0;

    assert(first <= index);

    const token = context.tokens[index];
    const line = context.line_of(token.offset);
    var code_before: ?Token = null;

    for (context.tokens[first..index]) |between| {
        if (Token.is_significant(between.kind)) code_before = between;
    }

    if (code_before) |code| {
        directives.is_trailing = context.line_of(code.end() - 1) == line;
        directives.mention = .none;
    } else {
        const reach: u32 = if (directives.is_trailing) 0 else 1;

        if (line > directives.line_last + reach) {
            directives.is_trailing = false;
            directives.mention = .none;
        }
    }

    directives.comment_last = index;
    directives.line_last = context.line_of(token.end() - 1);
}

fn is_tool_directive(text: []const u8) bool {
    assert(text.len >= line_opener.len);
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, line_opener)) return false;

    const body = text[line_opener.len..];

    for (tool_words) |word| {
        if (std.mem.startsWith(u8, body, word)) return true;
    }

    const colon = std.mem.findScalar(u8, body, ':') orelse return false;
    if (colon == 0) return false;
    if (colon + 1 == body.len) return false;
    if (!is_tool_name_byte(body[colon + 1])) return false;

    for (body[0..colon]) |byte| {
        if (!is_tool_name_byte(byte)) return false;
    }

    return true;
}

fn is_tool_name_byte(byte: u8) bool {
    return std.ascii.isLower(byte) or std.ascii.isDigit(byte);
}

fn silences_a_checker(text: []const u8) bool {
    assert(std.mem.startsWith(u8, text, line_opener));
    assert(text.len <= std.math.maxInt(u32));

    if (silences_golangci(text)) return true;
    if (silences_gosec(text)) return true;
    if (silences_revive(text)) return true;
    return silences_staticcheck(text);
}

fn silences_golangci(text: []const u8) bool {
    assert(std.mem.startsWith(u8, text, line_opener));

    const body = std.mem.trimStart(u8, text, golangci_opener_bytes);

    assert(body.len <= text.len - line_opener.len);

    if (!std.mem.startsWith(u8, body, golangci_marker)) return false;
    if (body.len == golangci_marker.len) return true;

    return switch (body[golangci_marker.len]) {
        ' ', ':' => true,
        else => false,
    };
}

fn silences_gosec(text: []const u8) bool {
    assert(std.mem.startsWith(u8, text, line_opener));
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, gosec_marker)) return false;
    if (text.len == gosec_marker.len) return true;
    return text[gosec_marker.len] == ' ';
}

fn silences_revive(text: []const u8) bool {
    assert(std.mem.startsWith(u8, text, line_opener));

    const body = std.mem.trimStart(u8, text[line_opener.len..], scan.ascii_whitespace);

    assert(body.len <= text.len - line_opener.len);

    if (!std.mem.startsWith(u8, body, revive_marker)) return false;

    var rest = body[revive_marker.len..];

    for (revive_modifiers) |modifier| {
        if (std.mem.startsWith(u8, rest, modifier)) {
            rest = rest[modifier.len..];

            break;
        }
    }

    if (std.mem.startsWith(u8, rest, ":")) {
        const names_end = std.mem.findAny(u8, rest, scan.ascii_whitespace) orelse rest.len;
        if (names_end == 1) return false;

        rest = rest[names_end..];
    }

    const reason = std.mem.trimStart(u8, rest, scan.ascii_whitespace);
    if (reason.len == 0) return true;
    return std.mem.findScalar(u8, rest[0 .. rest.len - reason.len], ' ') != null;
}

fn silences_staticcheck(text: []const u8) bool {
    assert(std.mem.startsWith(u8, text, line_opener));
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, staticcheck_marker)) return false;

    var fields = std.mem.splitScalar(u8, text[staticcheck_marker.len..], ' ');
    const command = fields.first();
    if (!scan.word_in(&staticcheck_commands, command)) return false;

    const checks = fields.next() orelse return false;

    assert(checks.len < text.len);

    return fields.next() != null;
}

fn tag_opener(directives: *GoDirectives, text: []const u8) ?u32 {
    assert(text.len >= line_opener.len);
    assert(text.len <= std.math.maxInt(u32));

    if (directives.mention == .in_prose) return null;
    if (is_tool_directive(text)) return null;

    var searched: u32 = line_opener.len;

    for (0..text.len) |_| {
        const found = std.mem.findPos(u8, text, searched, gosec_tag) orelse return null;
        const opener: u32 = @intCast(found);
        const before = std.mem.trimEnd(u8, text[line_opener.len..opener], blanks);
        const leads_a_line = before.len == 0 or before[before.len - 1] == '\n';

        assert(opener >= searched);

        if (leads_a_line) {
            directives.mention = .leads_a_line;

            return opener;
        }

        if (directives.mention == .none) {
            directives.mention = .in_prose;

            return null;
        }

        searched = opener + gosec_tag_bytes;
    }

    return null;
}
