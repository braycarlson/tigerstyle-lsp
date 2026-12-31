const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Language = scylla.Language;
const LexHarness = scylla.testing.LexHarness;
const PRNG = scylla.testing.PRNG;
const Span = scylla.Span;
const Token = scylla.Token;

edit_count: u32,
edits: [edit_count_max]Edit,
held: []u8,
length: u32,
lexed: LexHarness,
spare: []u8,

const Mutation = @This();

pub const Sample = struct {
    language: Language,
    source: []const u8,
};

const Edit = struct {
    count: u32,
    head: []const u8,
    span: Span,
    tail: []const u8,

    fn deletion(span: Span) Edit {
        assert(span.length > 0);

        return .{ .count = 0, .head = "", .span = span, .tail = "" };
    }

    fn insertion(offset: u32, text: []const u8) Edit {
        assert(text.len > 0);

        return .{
            .count = 1,
            .head = text,
            .span = .{ .length = 0, .offset = offset },
            .tail = "",
        };
    }

    fn replacement(span: Span, text: []const u8) Edit {
        assert(span.length > 0);
        assert(text.len > 0);

        return .{ .count = 1, .head = text, .span = span, .tail = "" };
    }
};

const Kind = enum {
    blank_lines_change,
    block_empty,
    comments_add,
    group_empty,
    line_endings_switch,
    name_rename,
    name_replace,
    number_replace,
    return_parenthesize,
    sample_append,
    statement_delete,
    statement_repeat,
    statement_swap,
};

const Line = struct {
    first: u32,
    last: u32,
    span: Span,

    fn content(line: *const Line, tokens: []const Token) Span {
        assert(line.first <= line.last);
        assert(line.last < tokens.len);

        const start = tokens[line.first].offset;

        return .{ .length = line.span.end() - start, .offset = start };
    }

    fn indentation(line: *const Line, tokens: []const Token) Span {
        assert(line.first < tokens.len);

        const start = tokens[line.first].offset;

        assert(start >= line.span.offset);

        return .{ .length = start - line.span.offset, .offset = line.span.offset };
    }
};

const attempt_count_max: u32 = 16;
const chance: u32 = 4;
const edit_count_max: u32 = 1_024;
const name_long = &@as([300]u8, @splat('a'));
const package_word = "package";
const repeat_count_max: u32 = 40;
const step_count_max: u32 = 4;
const names_odd = [_][]const u8{ "_", "err", name_long, "result", "self", "x", "\u{c9}" };
const numbers_odd = [_][]const u8{
    "0",
    "0b1",
    "0x7fffffff",
    "1",
    "1.5",
    "18446744073709551615",
    "1_000",
    "99999999999999999999999999999",
};
const prefixes_odd = [_][]const u8{ "__", "count_", "max_", "new_", "\u{e9}" };
const suffixes_odd = [_][]const u8{ "_", "Max", "_count" };

comptime {
    assert(edit_count_max > repeat_count_max);
    assert(name_long.len > 100);
}

pub fn init(gpa: std.mem.Allocator, source_bytes_max: u32) std.mem.Allocator.Error!Mutation {
    assert(source_bytes_max > 0);

    const held = try gpa.alloc(u8, source_bytes_max);
    errdefer gpa.free(held);

    const spare = try gpa.alloc(u8, source_bytes_max);
    errdefer gpa.free(spare);

    const mutation: Mutation = .{
        .edit_count = 0,
        .edits = undefined,
        .held = held,
        .length = 0,
        .lexed = try .init(gpa, source_bytes_max),
        .spare = spare,
    };

    assert(mutation.held.len == mutation.spare.len);

    return mutation;
}

pub fn deinit(mutation: *Mutation, gpa: std.mem.Allocator) void {
    assert(mutation.held.len == mutation.spare.len);
    assert(mutation.length <= mutation.held.len);

    mutation.lexed.deinit(gpa);
    gpa.free(mutation.spare);
    gpa.free(mutation.held);
    mutation.* = undefined;
}

pub fn mutated(mutation: *Mutation, prng: *PRNG, samples: []const Sample) Sample {
    assert(samples.len > 0);
    assert(samples.len <= std.math.maxInt(u32));

    const sample = samples[prng.index(@intCast(samples.len))];

    mutation.load(sample.source);

    for (0..1 + prng.index(step_count_max)) |_| {
        const kind = prng.enum_uniform(Kind);
        const other = samples[prng.index(@intCast(samples.len))];

        mutation.step(prng, kind, .{ .language = sample.language, .source = other.source });
    }

    return .{ .language = sample.language, .source = mutation.source() };
}

fn load(mutation: *Mutation, text: []const u8) void {
    assert(text.len <= mutation.held.len);
    assert(mutation.held.len <= std.math.maxInt(u32));

    @memcpy(mutation.held[0..text.len], text);
    mutation.length = @intCast(text.len);
}

fn source(mutation: *const Mutation) []const u8 {
    assert(mutation.length <= mutation.held.len);

    return mutation.held[0..mutation.length];
}

fn step(mutation: *Mutation, prng: *PRNG, kind: Kind, other: Sample) void {
    assert(other.language.lexes());

    mutation.lexed.check(other.language, mutation.source());
    mutation.edit_count = 0;

    switch (kind) {
        .blank_lines_change => mutation.blank_lines_change(prng),
        .block_empty => mutation.group_empty(prng, .block_start),
        .comments_add => mutation.comments_add(prng, other.language),
        .group_empty => mutation.group_empty(prng, .{ .punctuation = .paren_open }),
        .line_endings_switch => mutation.line_endings_switch(),
        .name_rename => mutation.name_rename(prng),
        .name_replace => mutation.name_replace(prng),
        .number_replace => mutation.number_replace(prng),
        .return_parenthesize => mutation.return_parenthesize(prng),
        .sample_append => mutation.sample_append(other.source),
        .statement_delete => mutation.statement_delete(prng, other.language),
        .statement_repeat => mutation.statement_repeat(prng, other.language),
        .statement_swap => mutation.statement_swap(prng, other.language),
    }

    mutation.edits_apply();
}

fn edits_apply(mutation: *Mutation) void {
    assert(mutation.edit_count <= edit_count_max);

    const text = mutation.source();
    var end_previous: u32 = 0;
    var writer: std.Io.Writer = .fixed(mutation.spare);

    for (mutation.edits[0..mutation.edit_count]) |*edit| {
        assert(edit.span.offset >= end_previous);

        const kept = text[end_previous..edit.span.offset];

        edit_write(&writer, edit, kept) catch |err| switch (err) {
            error.WriteFailed => return,
        };

        end_previous = edit.span.end();
    }

    writer.writeAll(text[end_previous..]) catch |err| switch (err) {
        error.WriteFailed => return,
    };

    const length_new: u32 = @intCast(writer.buffered().len);

    assert(length_new <= mutation.spare.len);

    std.mem.swap([]u8, &mutation.held, &mutation.spare);
    mutation.length = length_new;
}

fn edit_write(
    writer: *std.Io.Writer,
    edit: *const Edit,
    kept: []const u8,
) std.Io.Writer.Error!void {
    assert(edit.count <= repeat_count_max);
    assert(kept.len <= std.math.maxInt(u32));

    try writer.writeAll(kept);

    for (0..edit.count) |_| {
        try writer.writeAll(edit.head);
        try writer.writeAll(edit.tail);
    }
}

fn push(mutation: *Mutation, edit: *const Edit) void {
    assert(edit.span.end() <= mutation.length);
    assert(edit.count <= repeat_count_max);

    if (mutation.edit_count > 0) {
        assert(mutation.edits[mutation.edit_count - 1].span.end() <= edit.span.offset);
    }

    if (mutation.edit_count == edit_count_max) return;

    mutation.edits[mutation.edit_count] = edit.*;
    mutation.edit_count += 1;
}

fn blank_lines_change(mutation: *Mutation, prng: *PRNG) void {
    const text = mutation.source();
    const adds = prng.boolean();

    assert(mutation.edit_count == 0);

    for (text, 0..) |byte, position| {
        if (byte != '\n') continue;

        const after: u32 = @intCast(position + 1);

        if (adds) {
            if (prng.index(chance) == 0) mutation.push(&.insertion(after, "\n"));

            continue;
        }

        if (!std.mem.startsWith(u8, text[after..], "\n")) continue;

        mutation.push(&.deletion(.{ .length = 1, .offset = @intCast(position) }));
    }

    assert(mutation.edit_count <= text.len);
}

fn comments_add(mutation: *Mutation, prng: *PRNG, language: Language) void {
    const comment = if (language == .python) "  # held" else " // held";
    const tokens = mutation.lexed.tokens.slice();

    assert(mutation.edit_count == 0);

    for (tokens, 0..) |token, index| {
        if (token.length == 0) continue;
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (!mutation.ends_its_line(@intCast(index))) continue;
        if (prng.index(chance) == 0) mutation.push(&.insertion(token.end(), comment));
    }

    assert(mutation.edit_count <= tokens.len);
}

fn ends_its_line(mutation: *const Mutation, index: u32) bool {
    const text = mutation.source();
    const tokens = mutation.lexed.tokens.slice();

    assert(index < tokens.len);

    const from = tokens[index].end();
    if (index + 1 == tokens.len) return std.mem.findScalarPos(u8, text, from, '\n') != null;

    const next = tokens[index + 1];
    if (next.kind == .newline) return true;
    return std.mem.findScalar(u8, text[from..next.offset], '\n') != null;
}

fn group_empty(mutation: *Mutation, prng: *PRNG, opener: Token.Kind) void {
    const tokens = mutation.lexed.tokens.slice();
    const open = mutation.token_chosen(prng, opener) orelse return;
    const close = partner_of(tokens, open) orelse return;

    assert(close > open);

    const from = tokens[open].end();
    const until = tokens[close].offset;
    if (from >= until) return;

    mutation.push(&.deletion(.{ .length = until - from, .offset = from }));

    assert(mutation.edit_count == 1);
}

fn line_endings_switch(mutation: *Mutation) void {
    const text = mutation.source();
    const paired = std.mem.find(u8, text, "\r\n") != null;

    assert(mutation.edit_count == 0);

    for (text, 0..) |byte, position| {
        if (byte != '\n') continue;

        const offset: u32 = @intCast(position);

        if (paired) {
            const follows_a_return = offset > 0 and text[offset - 1] == '\r';

            if (follows_a_return) {
                mutation.push(&.deletion(.{ .length = 1, .offset = offset - 1 }));
            }
        } else {
            mutation.push(&.insertion(offset, "\r"));
        }
    }

    assert(mutation.edit_count <= text.len);
}

fn name_rename(mutation: *Mutation, prng: *PRNG) void {
    const text = mutation.source();
    const tokens = mutation.lexed.tokens.slice();
    const chosen = mutation.token_chosen(prng, .identifier) orelse return;
    const name = tokens[chosen].span().text(text);
    const manner = prng.index(3);
    const prefix = prefixes_odd[prng.index(prefixes_odd.len)];
    const suffix = suffixes_odd[prng.index(suffixes_odd.len)];
    const whole = names_odd[prng.index(names_odd.len)];

    assert(name.len > 0);

    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, token.span().text(text), name)) continue;

        mutation.push(&(switch (manner) {
            0 => .insertion(token.offset, prefix),
            1 => .insertion(token.end(), suffix),
            else => .replacement(token.span(), whole),
        }));
    }

    assert(mutation.edit_count > 0);
}

fn name_replace(mutation: *Mutation, prng: *PRNG) void {
    const text = mutation.source();
    const tokens = mutation.lexed.tokens.slice();
    const chosen = mutation.token_chosen(prng, .identifier) orelse return;
    const other = mutation.token_chosen(prng, .identifier) orelse return;

    assert(tokens[chosen].kind == .identifier);
    assert(tokens[other].kind == .identifier);

    mutation.push(&.replacement(tokens[chosen].span(), tokens[other].span().text(text)));
}

fn number_replace(mutation: *Mutation, prng: *PRNG) void {
    const tokens = mutation.lexed.tokens.slice();
    const chosen = mutation.token_chosen(prng, .number) orelse return;
    const number = numbers_odd[prng.index(numbers_odd.len)];

    assert(tokens[chosen].kind == .number);

    mutation.push(&.replacement(tokens[chosen].span(), number));

    assert(mutation.edit_count == 1);
}

fn return_parenthesize(mutation: *Mutation, prng: *PRNG) void {
    const tokens = mutation.lexed.tokens.slice();
    const word = mutation.token_chosen(prng, .{ .keyword = .@"return" }) orelse return;
    const line = mutation.line_of(word) orelse return;

    assert(line.last >= word);

    const ends_with_a_semicolon = tokens[line.last].is_punctuation(.semicolon);
    const last = line.last - @intFromBool(ends_with_a_semicolon);
    if (last <= word) return;
    if (!balanced(tokens[word + 1 .. last + 1])) return;

    mutation.push(&.insertion(tokens[word + 1].offset, "((("));
    mutation.push(&.insertion(tokens[last].end(), ")))"));

    assert(mutation.edit_count == 2);
}

fn sample_append(mutation: *Mutation, other: []const u8) void {
    assert(other.len <= std.math.maxInt(u32));
    assert(mutation.edit_count == 0);

    var body = other;

    if (std.mem.startsWith(u8, body, package_word)) {
        _, body = std.mem.cutScalar(u8, body, '\n') orelse return;
    }

    if (body.len > 0) mutation.push(&.insertion(mutation.length, body));
}

fn statement_delete(mutation: *Mutation, prng: *PRNG, language: Language) void {
    const line = mutation.statement_chosen(prng, language) orelse return;

    assert(line.span.end() <= mutation.length);

    mutation.push(&.deletion(line.span));

    assert(mutation.edit_count == 1);
}

fn statement_repeat(mutation: *Mutation, prng: *PRNG, language: Language) void {
    const text = mutation.source();
    const tokens = mutation.lexed.tokens.slice();
    const line = mutation.statement_chosen(prng, language) orelse return;
    const target = mutation.statement_chosen(prng, language) orelse return;
    const count = if (prng.boolean()) 1 else 1 + prng.index(repeat_count_max);

    assert(count > 0);
    assert(count <= repeat_count_max);

    mutation.push(&.{
        .count = count,
        .head = target.indentation(tokens).text(text),
        .span = .{ .length = 0, .offset = target.span.offset },
        .tail = line.content(tokens).text(text),
    });
}

fn statement_swap(mutation: *Mutation, prng: *PRNG, language: Language) void {
    const text = mutation.source();
    const tokens = mutation.lexed.tokens.slice();
    const one = mutation.statement_chosen(prng, language) orelse return;
    const other = mutation.statement_chosen(prng, language) orelse return;
    if (one.first == other.first) return;

    const is_ordered = one.first < other.first;
    const upper = (if (is_ordered) one else other).content(tokens);
    const lower = (if (is_ordered) other else one).content(tokens);

    assert(upper.end() <= lower.offset);

    mutation.push(&.replacement(upper, lower.text(text)));
    mutation.push(&.replacement(lower, upper.text(text)));
}

fn token_chosen(mutation: *const Mutation, prng: *PRNG, kind: Token.Kind) ?u32 {
    const tokens = mutation.lexed.tokens.slice();

    assert(tokens.len <= std.math.maxInt(u32));

    if (tokens.len == 0) return null;

    const from = prng.index(@intCast(tokens.len));

    for (0..tokens.len) |step_taken| {
        const index: u32 = @intCast((from + step_taken) % tokens.len);
        const token = tokens[index];

        if (token.length == 0) continue;
        if (!token.kind.eql(kind)) continue;

        assert(index < tokens.len);

        return index;
    }

    return null;
}

fn statement_chosen(mutation: *const Mutation, prng: *PRNG, language: Language) ?Line {
    const tokens = mutation.lexed.tokens.slice();

    assert(tokens.len <= std.math.maxInt(u32));

    if (tokens.len == 0) return null;

    for (0..attempt_count_max) |_| {
        const line = mutation.line_of(prng.index(@intCast(tokens.len))) orelse continue;
        if (is_statement(tokens[line.first .. line.last + 1], language)) return line;
    }

    return null;
}

fn line_of(mutation: *const Mutation, index: u32) ?Line {
    const text = mutation.source();
    const tokens = mutation.lexed.tokens.slice();

    assert(index < tokens.len);

    const offset = tokens[index].offset;
    const before = std.mem.findScalarLast(u8, text[0..offset], '\n');
    const after = std.mem.findScalarPos(u8, text, offset, '\n');
    const from: u32 = if (before) |held| @intCast(held + 1) else 0;
    const until: u32 = if (after) |held| @intCast(held + 1) else mutation.length;
    var first = index;
    var last = index;

    for (0..index) |_| {
        if (tokens[first - 1].offset < from) break;

        first -= 1;
    }

    for (index + 1..tokens.len) |next| {
        if (tokens[next].offset >= until) break;

        last = @intCast(next);
    }

    if (first > 0) {
        if (tokens[first - 1].end() > from) return null;
    }

    if (tokens[last].end() > until) return null;

    return .{
        .first = first,
        .last = last,
        .span = .{ .length = until - from, .offset = from },
    };
}

fn is_statement(tokens: []const Token, language: Language) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= std.math.maxInt(u32));

    if (!balanced(tokens)) return false;

    var last: ?Token = null;

    for (tokens) |token| {
        switch (token.kind) {
            .comment, .newline => {},
            else => last = token,
        }
    }

    const ending = last orelse return false;

    switch (tokens[0].kind) {
        .keyword => |keyword| switch (keyword) {
            .branch_else, .except => return false,
            else => {},
        },
        .punctuation => return false,
        else => {},
    }

    return switch (language) {
        .javascript, .rust, .typescript, .zig => ending.is_punctuation(.semicolon),
        else => ending.ends_a_value(),
    };
}

fn balanced(tokens: []const Token) bool {
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.opens_a_group_or_block()) depth += 1;

        if (token.closes_a_group_or_block()) {
            if (depth == 0) return false;

            depth -= 1;
        }
    }

    assert(depth <= tokens.len);

    return depth == 0;
}

fn partner_of(tokens: []const Token, open: u32) ?u32 {
    assert(open < tokens.len);
    assert(tokens[open].opens_a_group_or_block());

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, position| {
        if (token.opens_a_group_or_block()) depth += 1;

        if (token.closes_a_group_or_block()) {
            depth -= 1;

            if (depth == 0) return @intCast(position);
        }
    }

    return null;
}

fn expect_step(kind: Kind, sample: Sample, expected: []const u8) !void {
    assert(sample.source.len > 0);

    const gpa = std.testing.allocator;
    var mutation: Mutation = try .init(gpa, 256);
    defer mutation.deinit(gpa);

    var prng = PRNG.init(1);

    mutation.load(sample.source);
    mutation.step(&prng, kind, sample);

    try std.testing.expectEqualStrings(expected, mutation.source());
}

test "each mutation changes the part it names" {
    const zig = "fn f() void {\n    a(1);\n}\n";

    try expect_step(.block_empty, .{ .language = .zig, .source = zig }, "fn f() void {}\n");

    try expect_step(.statement_delete, .{ .language = .zig, .source = zig }, "fn f() void {\n}\n");

    try expect_step(
        .group_empty,
        .{ .language = .python, .source = "a(1, b)\n" },
        "a()\n",
    );
    try expect_step(
        .line_endings_switch,
        .{ .language = .go, .source = "package p\n\nvar a = 1\n" },
        "package p\r\n\r\nvar a = 1\r\n",
    );
    try expect_step(
        .return_parenthesize,
        .{ .language = .rust, .source = "fn f() -> u8 {\n    return 1;\n}\n" },
        "fn f() -> u8 {\n    return (((1)));\n}\n",
    );
    try expect_step(
        .sample_append,
        .{ .language = .go, .source = "package p\n\nvar a = 1\n" },
        "package p\n\nvar a = 1\n\nvar a = 1\n",
    );
}

test "swapping two statements twice, or line endings twice, restores the source" {
    const gpa = std.testing.allocator;
    const text = "a = 1\nif a:\n    b(a)\nc = [a, 2]\n";
    var mutation: Mutation = try .init(gpa, 256);
    defer mutation.deinit(gpa);

    for ([_]Kind{ .line_endings_switch, .statement_swap }) |kind| {
        for (0..64) |seed| {
            mutation.load(text);

            for (0..2) |_| {
                var prng = PRNG.init(seed);

                mutation.step(&prng, kind, .{ .language = .python, .source = text });
            }

            try std.testing.expectEqualStrings(text, mutation.source());
        }
    }
}

test "a mutation that does not fit its buffer leaves the source as it was" {
    const gpa = std.testing.allocator;
    const text = "a = 1\nb = 2\n";
    var mutation: Mutation = try .init(gpa, text.len);
    defer mutation.deinit(gpa);

    var prng = PRNG.init(1);

    mutation.load(text);
    mutation.step(&prng, .line_endings_switch, .{ .language = .python, .source = text });

    try std.testing.expectEqualStrings(text, mutation.source());
}
