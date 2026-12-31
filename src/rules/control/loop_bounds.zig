const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const bounded_loops = @import("bounded_loops.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const BodyState = bounded_loops.BodyState;
const Context = @import("../context.zig");
const Loop = bounded_loops.Loop;
const Path = bounded_loops.Path;
const Search = bounded_loops.Search;
const Site = bounded_loops.Site;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;

const Bound = struct {
    offset: u32,
    path: *const Path,
    sized: bool,
};

const RangeQueue = struct {
    count: u32 = 0,
    items: [initializer_count_max]TokenRange = undefined,

    fn add(queue: *RangeQueue, range: TokenRange) bool {
        assert(range.start < range.end);
        assert(queue.count <= initializer_count_max);

        for (queue.items[0..queue.count]) |held| {
            if (held.start == range.start) return false;
        }

        if (queue.count == initializer_count_max) return false;

        queue.items[queue.count] = range;
        queue.count += 1;

        return true;
    }
};

const annotation_length_max: u32 = 32;
const growing_methods = [_][]const u8{ "append", "extend", "insert" };
const initializer_count_max: u32 = 8;
const measuring_word = "len";
const size_words = [_][]const u8{ "count", "len", "length", "size" };

pub fn written_in_loop(
    context: *const Context,
    loop: Loop,
    state: *const BodyState,
    bound: TokenRange,
) bool {
    assert(bound.start < bound.end);
    assert(bound.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    var queue: RangeQueue = .{};

    if (!queue.add(bound)) return true;

    for (0..initializer_count_max) |head| {
        if (head >= queue.count) return false;
        if (range_written(context, loop, state, &queue, queue.items[head])) return true;
    }

    assert(queue.count == initializer_count_max);

    return false;
}

fn range_written(
    context: *const Context,
    loop: Loop,
    state: *const BodyState,
    queue: *RangeQueue,
    range: TokenRange,
) bool {
    assert(loop.body.end <= context.tokens.len);
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!bounded_loops.is_a_segment(context, offset)) continue;
        if (bounded_loops.follows_a_separator(context, offset)) continue;
        if (bounded_loops.opens_a_path(context, .{ .end = range.end, .offset = offset })) continue;
        if (bounded_loops.calls_a_builtin(context, offset)) continue;

        const parsed = bounded_loops.read_path_span(context, .{
            .end = range.end,
            .start = offset,
        }) orelse continue;

        if (parsed.end < range.end) {
            if (context.tokens[parsed.end].is_punctuation(.paren_open)) continue;
        }

        const bound: Bound = .{
            .offset = offset,
            .path = &parsed.path,
            .sized = is_measured(context, .{ .end = parsed.end, .start = offset }),
        };

        if (!path_written(context, loop, state, &bound)) continue;

        const initializer = fixed_initializer(context, loop, &bound) orelse return true;
        if (!queue.add(initializer)) return true;
    }

    return false;
}

fn is_measured(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    switch (context.front.language) {
        .go, .odin, .python => {},
        .css, .javascript, .markup, .rust, .typescript, .zig => return false,
    }

    if (range.start < 2) return false;
    if (range.end >= context.tokens.len) return false;
    if (!context.tokens[range.end].is_punctuation(.paren_close)) return false;
    if (!context.tokens[range.start - 1].is_punctuation(.paren_open)) return false;

    const callee = context.tokens[range.start - 2];
    if (callee.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(callee), measuring_word)) return false;
    return !bounded_loops.follows_a_separator(context, range.start - 2);
}

fn path_written(
    context: *const Context,
    loop: Loop,
    state: *const BodyState,
    bound: *const Bound,
) bool {
    const path = bound.path;

    assert(path.count > 0);
    assert(loop.body.end <= context.tokens.len);

    if (holds_one_value(context, loop, bound)) return false;

    if (!bound.sized) {
        for (state.written_once.items[0..state.written_once.count]) |*written| {
            if (Path.starts_with(.{ .full = path, .prefix = written })) return true;
        }
    }

    if (path.count >= 2) {
        if (scan.word_in(&size_words, path.segments[path.count - 1])) {
            for (state.growing_containers.items[0..state.growing_containers.count]) |*container| {
                if (Path.starts_with(.{ .full = path, .prefix = container })) return true;
            }
        }
    }

    if (bound_by_each_pass(context, loop, bound)) return true;
    if (bounded_loops.rebound_in_body(context, loop, path)) return true;
    if (written_in(context, loop, bound, bounded_loops.continue_expression_range(context, loop))) {
        return true;
    }

    return written_in(context, loop, bound, loop.body);
}

fn bound_by_each_pass(context: *const Context, loop: Loop, bound: *const Bound) bool {
    assert(bound.path.count > 0);
    assert(loop.body.end <= context.tokens.len);

    if (loop.body.start == loop.body.end) return false;

    const span = context.tokens[bound.offset].span();
    const index = shape.binding_of(context, span) orelse return false;
    const declared = context.front.bindings().at(index).name.offset;
    const last = context.tokens[loop.body.end - 1].span();

    return declared >= context.tokens[loop.body.start].offset and declared < last.end();
}

fn written_in(
    context: *const Context,
    loop: Loop,
    bound: *const Bound,
    range: TokenRange,
) bool {
    assert(bound.path.count > 0);
    assert(range.start <= range.end);

    const search: Search = .{ .loop = loop, .path = bound.path };
    if (bounded_loops.written_in(context, &search, .{ .mutates = false, .range = range })) {
        if (!bound.sized) return true;
    }

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!bounded_loops.names_root(context, offset, bound.path.segments[0])) continue;
        if (bounded_loops.shadowed(context, .{ .loop = loop, .offset = offset })) continue;

        const site: Site = .{
            .mutates = false,
            .offset = offset,
            .range = range,
            .rows_rebind = context.front.language == .python,
        };

        if (lent_for_writing(context, bound, site)) return true;

        if (bound.sized) {
            if (resized_at(context, bound, site)) return true;
        }
    }

    return false;
}

fn lent_for_writing(context: *const Context, bound: *const Bound, site: Site) bool {
    assert(bound.path.count > 0);
    assert(site.offset < site.range.end);

    if (!bounded_loops.borrowed(context, site.offset)) return false;

    const prefix = switch (bounded_loops.match_write_prefix(context, bound.path, site)) {
        .called, .mismatch => return false,
        .matched => |held| held,
    };

    if (prefix.matched != bound.path.count) return false;
    if (prefix.cursor >= site.range.end) return true;

    const next = context.tokens[prefix.cursor];
    return !next.is_punctuation(.bracket_open) and !next.is_punctuation(.dot);
}

fn holds_one_value(context: *const Context, loop: Loop, bound: *const Bound) bool {
    assert(bound.offset < context.tokens.len);
    assert(loop.body.start <= loop.body.end);

    if (bound.path.count != 1) return false;
    if (context.front.language == .rust) return false;

    const span = context.tokens[bound.offset].span();
    const index = shape.binding_of(context, span) orelse return false;
    const binding = context.front.bindings().at(index);
    if (binding.class != .constant) return false;

    const declared = context.lexer_index_from(binding.name.offset);
    return declared < loop.body.start or declared >= loop.body.end;
}

fn resized_at(context: *const Context, bound: *const Bound, site: Site) bool {
    assert(bound.sized);
    assert(site.offset < site.range.end);

    if (bounded_loops.deleted(context, site)) return true;

    const prefix = switch (bounded_loops.match_write_prefix(context, bound.path, site)) {
        .called, .mismatch => return false,
        .matched => |held| held,
    };

    if (prefix.matched == bound.path.count) {
        if (prefix.cursor < site.range.end) {
            const next = context.tokens[prefix.cursor];
            const rest: TokenRange = .{ .end = site.range.end, .start = prefix.cursor };
            if (next.is_punctuation(.bracket_open)) return replaces_a_slice(context, prefix.cursor);
            if (grows_through(context, rest)) return true;
        }
    }

    return bounded_loops.writes_path_at(context, bound.path, site);
}

fn replaces_a_slice(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.bracket_open));

    if (context.front.language != .python) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (close <= open) return false;
    if (close + 1 >= context.tokens.len) return false;
    if (!context.tokens[close + 1].is_punctuation(.assign)) return false;

    var depth: u32 = 0;

    for (context.tokens[open + 1 .. close]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;

        if (depth == 0) {
            if (token.is_punctuation(.colon)) return true;
        }
    }

    return false;
}

fn grows_through(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (context.front.language != .python) return false;
    if (range.start + 2 >= range.end) return false;
    if (!context.tokens[range.start].is_punctuation(.dot)) return false;
    if (!context.tokens[range.start + 2].is_punctuation(.paren_open)) return false;

    return scan.word_in(&growing_methods, context.text(context.tokens[range.start + 1]));
}

fn fixed_initializer(context: *const Context, loop: Loop, bound: *const Bound) ?TokenRange {
    assert(bound.path.count > 0);
    assert(loop.body.end <= context.tokens.len);

    if (bound.path.count != 1) return null;

    const name = bound.path.segments[0];
    var found: ?TokenRange = null;

    for (loop.body.start..loop.body.end) |position| {
        const offset: u32 = @intCast(position);
        if (!bounded_loops.names_root(context, offset, name)) continue;

        const site: Site = .{
            .mutates = true,
            .offset = offset,
            .range = loop.body,
            .rows_rebind = context.front.language == .python,
        };

        if (assignment_after(context, .{ .end = loop.body.end, .start = offset })) |operator| {
            if (found != null) return null;
            if (!stands_alone(context, offset)) return null;

            found = value_range(context, .{ .end = loop.body.end, .start = operator + 1 }) orelse
                return null;
        } else if (bounded_loops.writes_path_at(context, bound.path, site)) {
            return null;
        } else continue;
    }

    return found;
}

fn assignment_after(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const next = range.start + 1;
    if (next >= range.end) return null;

    assert(next < range.end);

    if (assigns(context.tokens[next])) return next;

    const is_typed = context.tokens[next].is_punctuation(.colon) or
        (context.front.language == .go and range.start > 0 and
            context.tokens[range.start - 1].is_keyword(.mutable));

    if (!is_typed) return null;

    const last = @min(range.end, next + annotation_length_max);

    for (context.tokens[next..last], next..) |token, index| {
        if (assigns(token)) {
            const found: u32 = @intCast(index);

            assert(found < range.end);

            return found;
        }

        if (token.kind == .newline) return null;
        if (token.is_punctuation(.semicolon)) return null;
        if (token.is_punctuation(.comma)) return null;
    }

    return null;
}

fn assigns(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const held = token.is_punctuation(.assign) or token.is_punctuation(.assign_declare);

    assert(token.length > 0 or !held);
    if (held) assert(token.kind == .punctuation);

    return held;
}

fn stands_alone(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);
    assert(context.tokens[offset].kind != .newline);

    const before = context.significant_before(offset) orelse return true;
    const token = context.tokens[before];

    return !token.is_punctuation(.comma) and !token.is_punctuation(.paren_open) and
        !token.is_punctuation(.bracket_open) and !assigns(token);
}

fn value_range(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const end = bounded_loops.expression_end(context, range);
    const value = bounded_loops.trimmed_range(context, .{ .end = end, .start = range.start });
    if (value.start >= value.end) return null;

    if (end < range.end) {
        if (context.tokens[end].is_punctuation(.comma)) return null;
    }

    for (context.tokens[value.start..value.end], value.start..) |token, position| {
        const index: u32 = @intCast(position);
        if (assigns(token)) return null;
        if (token.kind == .block_start) return null;
        if (!token.is_punctuation(.paren_open)) continue;
        if (index == value.start) continue;

        const callee = context.tokens[index - 1];
        if (callee.kind != .identifier) continue;
        if (!converts(context, index - 1)) return null;
    }

    return value;
}

fn converts(context: *const Context, callee: u32) bool {
    assert(callee < context.tokens.len);
    assert(context.tokens[callee].kind == .identifier);

    if (bounded_loops.follows_a_separator(context, callee)) return false;
    if (bounded_loops.calls_a_builtin(context, callee)) return true;

    const name = context.text(context.tokens[callee]);
    return std.mem.eql(u8, name, measuring_word) or support.is_primitive_type(context, name);
}
