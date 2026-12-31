const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const scan = scylla.scan;
const support = @import("support.zig");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const Front = scylla.Front;
const Postings = @import("../linter.zig").Postings;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;

front: ?*const Front,
postings: Postings,
rows: []Row,

const Subscripts = @This();

pub const Query = struct {
    name: []const u8,
    range: TokenRange,
    scope: u32 = scope_none,
};

const Open = struct {
    opener: u32,
    partner: u32,
};

const Row = struct {
    open: Open,
    scope: u32,
    token: u32,
};

const Search = struct {
    position: u32,
    rows: []const Row,

    fn precedes(search: Search, row: u32) bool {
        assert(row < search.rows.len);

        return search.rows[row].token < search.position;
    }
};

const depth_max = scylla.limits.bracket_depth_max;
const lifetime_mark = "'";
const pattern_word = "case";
const primary_closers = [_][]const u8{ ")", ".*", "]", "}" };
const scope_none: u32 = std.math.maxInt(u32);
const subscript_opener = "[";

pub fn init(gpa: std.mem.Allocator, token_count_max: u32) std.mem.Allocator.Error!Subscripts {
    assert(token_count_max > 0);

    var postings: Postings = try .init(gpa, token_count_max);
    errdefer postings.deinit(gpa);

    const rows = try StaticAllocator.reserve(Row, gpa, token_count_max);

    assert(rows.len == token_count_max);

    return .{ .front = null, .postings = postings, .rows = rows };
}

pub fn deinit(subscripts: *Subscripts, gpa: std.mem.Allocator) void {
    assert(subscripts.rows.len == subscripts.postings.rows.len);

    StaticAllocator.release(Row, gpa, subscripts.rows);
    subscripts.postings.deinit(gpa);
    subscripts.* = undefined;
}

pub fn reset(subscripts: *Subscripts) void {
    subscripts.front = null;

    assert(subscripts.rows.len > 0);
}

pub fn ensure(subscripts: *Subscripts, context: *const Context) void {
    const tokens = context.tokens;

    assert(tokens.len <= subscripts.rows.len);

    if (subscripts.front) |held| {
        assert(held == context.front);

        return;
    }

    subscripts.postings.clear();

    var opened: [depth_max]Open = undefined;
    var depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (depth > 0) {
            if (opened[depth - 1].partner == index) depth -= 1;
        }

        if (subscript_opened_by(context, index)) |open| {
            opened[depth] = open;
            depth += 1;

            continue;
        }

        if (depth == 0) continue;
        if (token.kind != .identifier) continue;

        subscripts.collect(context, .{ .open = opened[depth - 1], .token = index });
    }

    subscripts.postings.settle();
    subscripts.front = context.front;

    assert(depth == 0);
}

fn subscript_opened_by(context: *const Context, index: u32) ?Open {
    assert(index < context.tokens.len);

    if (!opens_a_subscript(context, index)) return null;

    const partner = context.pairs.partner_of(index) orelse return null;
    if (partner <= index) return null;

    assert(partner < context.tokens.len);

    return .{ .opener = index, .partner = partner };
}

fn collect(
    subscripts: *Subscripts,
    context: *const Context,
    read: struct { open: Open, token: u32 },
) void {
    assert(read.open.opener < read.token);
    assert(read.token < read.open.partner);

    if (names_a_lifetime(context, read.token)) return;
    if (names_a_member(context, read.token)) return;
    if (names_a_keyword_argument(context, read.token)) return;

    var scope = scope_none;
    const token = context.tokens[read.token];

    if (context.front.language == .python) {
        scope = python_scope_of(context, token) orelse return;
    }

    const row = subscripts.postings.push(slot_of(context, context.text(token), scope));

    subscripts.rows[row] = .{ .open = read.open, .scope = scope, .token = read.token };
}

pub fn reads(subscripts: *const Subscripts, context: *const Context, query: *const Query) bool {
    const range = query.range;

    assert(subscripts.front == context.front);
    assert(range.start <= range.end);

    const rows = subscripts.postings.of(slot_of(context, query.name, query.scope));
    const search: Search = .{ .position = range.start, .rows = subscripts.rows };
    const first = std.sort.partitionPoint(u32, rows, search, Search.precedes);

    for (rows[first..]) |position| {
        const row = &subscripts.rows[position];
        if (row.token >= range.end) return false;
        if (row.open.opener < range.start) continue;
        if (row.open.partner > range.end) continue;
        if (row.scope != query.scope) continue;
        if (std.mem.eql(u8, context.text(context.tokens[row.token]), query.name)) return true;
    }

    return false;
}

fn slot_of(context: *const Context, name: []const u8, scope: u32) u32 {
    assert(name.len > 0);
    if (scope != scope_none) assert(scope < context.front.bindings().scope_count());

    var hasher: std.hash.Fnv1a_32 = .init();

    hasher.update(name);
    hasher.update(std.mem.asBytes(&scope));

    const slot = hasher.final() % Postings.slot_count;

    assert(slot < Postings.slot_count);

    return slot;
}

fn names_a_lifetime(context: *const Context, index: u32) bool {
    assert(index > 0);
    assert(index < context.tokens.len);

    const mark = context.tokens[index - 1];
    if (mark.end() != context.tokens[index].offset) return false;
    return std.mem.eql(u8, context.text(mark), lifetime_mark);
}

fn names_a_member(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const before = context.significant_before(index) orelse return false;

    assert(before < index);

    return naming.is_member_dot(context, context.tokens[before]);
}

fn names_a_keyword_argument(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const after = context.significant_after(index) orelse return false;

    assert(after > index);

    return context.tokens[after].is_punctuation(.assign);
}

fn opens_a_subscript(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const opener = tokens[index];
    if (!std.mem.eql(u8, context.text(opener), subscript_opener)) return false;
    if (opens_a_line(context, index)) return false;
    if (context.view_at(.type, opener.offset) != null) return false;

    const before = context.significant_before(index) orelse return false;
    const held = tokens[before];

    assert(before < index);

    if (closes_a_force_unwrap(context, before)) return true;

    return switch (held.kind) {
        .identifier => !opens_a_pattern(context, before),
        .string => string_accepts_subscript(context, held),
        else => scan.word_in(&primary_closers, context.text(held)),
    };
}

fn opens_a_line(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..index + 1) |_| {
        if (cursor == 0) return true;

        cursor -= 1;

        switch (context.tokens[cursor].kind) {
            .block_end, .block_start, .comment => {},
            .newline => return true,
            else => return false,
        }
    }

    return true;
}

fn opens_a_pattern(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!std.mem.eql(u8, context.text(token), pattern_word)) return false;
    if (!opens_a_line(context, index)) return false;

    return context.inside(.match, token.offset);
}

fn string_accepts_subscript(context: *const Context, token: Token) bool {
    assert(token.kind == .string);
    assert(token.end() <= context.source.len);

    if (context.front.language != .python) return true;

    const exact = token.exact_kind(scylla.python.Kind) orelse return true;

    return switch (exact) {
        .f_string_end, .string_bytes, .string_format, .string_plain => true,
        else => false,
    };
}

fn closes_a_force_unwrap(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const dot = context.significant_before(index) orelse return false;

    return support.starts_a_force_unwrap(context, context.tokens, dot);
}

fn python_scope_of(context: *const Context, token: Token) ?u32 {
    assert(context.front.language == .python);
    assert(token.kind == .identifier);

    const bindings = context.front.bindings();
    const bound = python_binding_of(context, token.span()) orelse return null;
    const held = bindings.at(bound);
    if (!std.mem.eql(u8, context.span_text(held.name), context.text(token))) return null;

    return held.scope;
}

fn python_binding_of(context: *const Context, name: Span) ?u32 {
    assert(context.front.language == .python);
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();

    const reference = bindings.reference_bound_named(name) orelse
        return python_binding_index_at(context, name);

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) index else null,
        else => null,
    };
}

pub fn python_binding_index_at(context: *const Context, span: Span) ?u32 {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_at(span.offset);
    var fallback: ?u32 = null;

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse break;
        const held = bindings.at(index);
        if (held.name.offset != span.offset) continue;
        if (held.name.length != span.length) continue;

        if (held.class != .other) {
            assert(index < bindings.count());

            return index;
        }

        fallback = index;
    }

    return fallback;
}

fn scan_reads(context: *const Context, query: *const Query) bool {
    const range = query.range;

    assert(query.name.len > 0);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |index| {
        const open = subscript_opened_by(context, @intCast(index)) orelse continue;
        if (open.partner > range.end) continue;

        for (context.tokens[index + 1 .. open.partner], index + 1..) |token, held| {
            const position: u32 = @intCast(held);
            if (token.kind != .identifier) continue;
            if (!std.mem.eql(u8, context.text(token), query.name)) continue;
            if (names_a_lifetime(context, position)) continue;
            if (names_a_member(context, position)) continue;
            if (names_a_keyword_argument(context, position)) continue;
            if (context.front.language != .python) return true;
            if (python_scope_of(context, token) == query.scope) return true;
        }
    }

    return false;
}

fn expect_reads(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(source.len > 0);

    var fixture: testing.Fixture = undefined;
    try fixture.init(language, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const bindings = context.front.bindings();
    var count: u32 = 0;

    for (0..bindings.count()) |position| {
        const binding = bindings.at(@intCast(position));

        for (0..context.front.node_count()) |node| {
            const view = context.view(@intCast(node));

            switch (view.category()) {
                .file, .function => {},
                else => continue,
            }

            const query: Query = .{
                .name = context.span_text(binding.name),
                .range = .{
                    .end = context.lexer_index_from(view.span().end()),
                    .start = context.lexer_index_from(view.span().offset),
                },
                .scope = if (language == .python) binding.scope else scope_none,
            };

            const held = context.subscripts_of().reads(context, &query);

            try std.testing.expectEqual(scan_reads(context, &query), held);

            if (held) count += 1;
        }
    }

    try std.testing.expectEqual(expected, count);
}

test "a name is read in a subscript when a scan of the brackets says so" {
    try expect_reads(.python,
        \\index = 1
        \\other = [index]
        \\def read(items, index, size):
        \\    first = items[index]
        \\    second = items[items[size] + held(index=1)].size
        \\    def inner(size): return first[second[size]]
        \\    match size:
        \\        case [third, fourth]: return third
        \\    return items[lambda size: size]
        \\
    , 14);

    try expect_reads(.rust,
        \\fn read<'size>(items: &'size [u32], index: usize, size: usize) -> u32 {
        \\    let [first, second] = [index, size];
        \\    let inner = |third: usize| items[held.index][third];
        \\    items[items[first] as usize] + inner(second)
        \\}
        \\
    , 6);

    try expect_reads(.zig,
        \\fn read(items: []const u32, index: usize, size: usize) u32 {
        \\    const first: [size]u32 = @splat(0);
        \\    const held = struct { fn of(third: usize) u32 { return items[third]; } };
        \\    return items[index] + first[items[held.size]..].*[0];
        \\}
        \\
    , 9);
}
