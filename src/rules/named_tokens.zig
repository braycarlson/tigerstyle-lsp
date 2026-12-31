const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const support = @import("support.zig");
const Context = @import("context.zig");
const Front = scylla.Front;
const Postings = @import("../linter.zig").Postings;
const StaticAllocator = scylla.StaticAllocator;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;

front: ?*const Front,
overflowed: bool,
positions: []u32,
postings: Postings,

const NamedTokens = @This();

const Role = enum {
    identifier,
    interpolation,
};

const Search = struct {
    position: u32,
    positions: []const u32,

    fn precedes(search: Search, row: u32) bool {
        assert(row < search.positions.len);

        return search.positions[row] < search.position;
    }
};

pub const Tokens = struct {
    context: *const Context,
    name: []const u8,
    positions: []const u32,
    role: Role,
    rows: []const u32,

    pub fn next(tokens: *Tokens) ?u32 {
        for (0..tokens.rows.len) |_| {
            const position = tokens.positions[tokens.rows[0]];

            tokens.rows = tokens.rows[1..];

            if (tokens.holds(position)) return position;
        }

        assert(tokens.rows.len == 0);

        return null;
    }

    pub fn next_last(tokens: *Tokens) ?u32 {
        for (0..tokens.rows.len) |_| {
            const position = tokens.positions[tokens.rows[tokens.rows.len - 1]];

            tokens.rows = tokens.rows[0 .. tokens.rows.len - 1];

            if (tokens.holds(position)) return position;
        }

        assert(tokens.rows.len == 0);

        return null;
    }

    fn holds(tokens: *const Tokens, position: u32) bool {
        assert(position < tokens.context.tokens.len);
        assert(tokens.name.len > 0);

        const text = tokens.context.text(tokens.context.tokens[position]);

        return switch (tokens.role) {
            .identifier => std.mem.eql(u8, text, tokens.name),
            .interpolation => support.interpolates(&.{ .name = tokens.name, .text = text }),
        };
    }
};

pub const Words = struct {
    cursor: u32,
    text: []const u8,

    pub fn init(text: []const u8) Words {
        assert(text.len <= std.math.maxInt(u32));

        return .{ .cursor = 0, .text = text };
    }

    pub fn next(words: *Words) ?[]const u8 {
        assert(words.cursor <= words.text.len);

        for (words.text[words.cursor..]) |byte| {
            if (is_word_byte(byte)) break;

            words.cursor += 1;
        }

        const start = words.cursor;

        for (words.text[start..]) |byte| {
            if (!is_word_byte(byte)) break;

            words.cursor += 1;
        }

        if (words.cursor == start) return null;

        assert(words.cursor <= words.text.len);

        return words.text[start..words.cursor];
    }
};

const decimal_digits = "0123456789";
const strings_slot: u32 = 0;

pub fn init(gpa: std.mem.Allocator, token_count_max: u32) std.mem.Allocator.Error!NamedTokens {
    assert(token_count_max > 0);

    var postings: Postings = try .init(gpa, token_count_max);
    errdefer postings.deinit(gpa);

    const positions = try StaticAllocator.reserve(u32, gpa, token_count_max);

    assert(positions.len == token_count_max);

    return .{ .front = null, .overflowed = false, .positions = positions, .postings = postings };
}

pub fn deinit(named: *NamedTokens, gpa: std.mem.Allocator) void {
    assert(named.positions.len == named.postings.rows.len);

    StaticAllocator.release(u32, gpa, named.positions);
    named.postings.deinit(gpa);
    named.* = undefined;
}

pub fn reset(named: *NamedTokens) void {
    named.front = null;

    assert(named.positions.len > 0);
}

pub fn ensure(named: *NamedTokens, context: *const Context) void {
    const tokens = context.tokens;

    assert(tokens.len <= named.positions.len);

    if (named.front) |held| {
        assert(held == context.front);

        return;
    }

    const interpolating = strings_interpolate(context.front.language);

    named.overflowed = false;
    named.postings.clear();

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        const text = context.text(token);

        if (stands_for_a_name(token)) {
            named.collect(.{ .position = index, .slot = slot_of(text, .identifier) });
        } else if (interpolating) {
            if (holds_a_field(token, text)) {
                named.collect(.{ .position = index, .slot = strings_slot });
            }
        } else {
            continue;
        }
    }

    if (interpolating) named.collect_words(context);

    named.postings.settle();
    named.front = context.front;

    assert(named.postings.count <= named.positions.len);
}

fn collect(named: *NamedTokens, bounds: struct { position: u32, slot: u32 }) void {
    assert(bounds.slot < Postings.slot_count);
    assert(bounds.position < named.positions.len);
    assert(named.postings.count < named.positions.len);

    const row = named.postings.push(bounds.slot);

    named.positions[row] = bounds.position;
}

fn collect_words(named: *NamedTokens, context: *const Context) void {
    assert(!named.overflowed);
    assert(strings_interpolate(context.front.language));

    for (context.tokens, 0..) |token, position| {
        const text = context.text(token);
        if (!holds_a_field(token, text)) continue;

        var words: Words = .init(text);

        for (0..text.len) |_| {
            const word = words.next() orelse break;
            const start = words.cursor - word.len;
            const closes_a_width = words.cursor < text.len and text[words.cursor] == '$';
            const opens_a_field = start > 0 and text[start - 1] == '{';

            if (closes_a_width) {
                const sized = std.mem.trimStart(u8, word, decimal_digits);
                if (sized.len > 0) named.collect_word(sized, @intCast(position));
            }

            if (opens_a_field) named.collect_word(word, @intCast(position));
        }
    }
}

fn collect_word(named: *NamedTokens, word: []const u8, position: u32) void {
    assert(word.len > 0);
    assert(position < named.positions.len);

    if (named.postings.count == named.positions.len) {
        named.overflowed = true;

        return;
    }

    named.collect(.{ .position = position, .slot = slot_of(word, .interpolation) });
}

pub fn identifiers(
    named: *const NamedTokens,
    context: *const Context,
    options: struct { name: []const u8, range: TokenRange },
) Tokens {
    assert(named.front == context.front);
    assert(options.name.len > 0);

    return named.found(context, &.{
        .name = options.name,
        .range = options.range,
        .role = .identifier,
        .slot = slot_of(options.name, .identifier),
    });
}

pub fn interpolations(
    named: *const NamedTokens,
    context: *const Context,
    options: struct { name: []const u8, range: TokenRange },
) Tokens {
    assert(named.front == context.front);
    assert(options.name.len > 0);

    var words: Words = .init(options.name);
    const word = words.next() orelse "";
    const whole = word.len == options.name.len;
    const listed = whole and !named.overflowed;

    return named.found(
        context,
        &.{
            .name = options.name,
            .range = options.range,
            .role = .interpolation,
            .slot = if (listed) slot_of(options.name, .interpolation) else strings_slot,
        },
    );
}

fn found(
    named: *const NamedTokens,
    context: *const Context,
    options: *const struct { name: []const u8, range: TokenRange, role: Role, slot: u32 },
) Tokens {
    assert(options.range.start <= options.range.end);
    assert(options.range.end <= context.tokens.len);

    const positions = named.positions[0..named.postings.count];
    const rows = named.postings.of(options.slot);
    const lowest: Search = .{ .position = options.range.start, .positions = positions };
    const highest: Search = .{ .position = options.range.end, .positions = positions };
    const first = std.sort.partitionPoint(u32, rows, lowest, Search.precedes);
    const after = std.sort.partitionPoint(u32, rows, highest, Search.precedes);

    assert(first <= after);

    return .{
        .context = context,
        .name = options.name,
        .positions = positions,
        .role = options.role,
        .rows = rows[first..after],
    };
}

fn holds_a_field(token: Token, text: []const u8) bool {
    assert(text.len == token.length);

    if (token.kind != .string) return false;
    return std.mem.findScalar(u8, text, '{') != null;
}

fn stands_for_a_name(token: Token) bool {
    if (token.kind == .identifier) return true;
    return token.is_keyword(.assert);
}

pub fn strings_interpolate(language: scylla.Language) bool {
    return switch (language) {
        .python, .rust => true,
        .css, .go, .javascript, .markup, .odin, .typescript, .zig => false,
    };
}

fn slot_of(name: []const u8, role: Role) u32 {
    assert(name.len <= std.math.maxInt(u32));

    const pair = std.hash.Fnv1a_32.hash(name) % @divFloor(Postings.slot_count, 2);

    const slot = switch (role) {
        .identifier => pair * 2,
        .interpolation => pair * 2 + 1,
    };

    assert(slot < Postings.slot_count);

    return slot;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

test "words splits a text at every byte no identifier holds" {
    var words: Words = .init("\"{first:>9} of {größe}\"");

    for ([_][]const u8{ "first", "9", "of", "größe" }) |wanted| {
        const held = words.next();

        try std.testing.expectEqualStrings(wanted, held.?);
    }

    const beyond = words.next();

    try std.testing.expectEqual(null, beyond);
}
