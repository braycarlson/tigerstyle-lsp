const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const Span = scylla.Span;
const Token = scylla.Token;

pub const Holdings = struct {
    keeps: bool,
    suppresses: bool,
};

pub const Suppressions = struct {
    context: *const Context,
    count: u32,
    lists: [depth_max]List,

    pub fn init(context: *const Context, arguments: TokenBounds) Suppressions {
        assert(arguments.start <= arguments.end);
        assert(holdings_of(context, arguments).keeps);

        var suppressions: Suppressions = .{ .context = context, .count = 0, .lists = undefined };

        suppressions.enter(arguments);

        return suppressions;
    }

    pub fn next(suppressions: *Suppressions) ?Span {
        const context = suppressions.context;

        assert(suppressions.count <= depth_max);

        for (0..context.tokens.len) |_| {
            if (suppressions.count == 0) return null;

            const list = &suppressions.lists[suppressions.count - 1];
            const run = list.run;

            list.run = null;

            const item = list.items.next() orelse {
                suppressions.count -= 1;

                if (run) |held| return span_of(context, .{ .is_last = true, .run = held });

                continue;
            };

            const nested = nested_in(context, item);

            const holdings: Holdings = if (nested) |arguments|
                holdings_of(context, arguments)
            else
                holdings_of_one(context, item);

            const is_removed = holdings.suppresses and !holdings.keeps;

            if (is_removed) {
                const start = if (run) |held| held.start else item.start;

                list.run = .{ .end = item.end, .start = start };

                continue;
            }

            if (nested) |arguments| {
                if (holdings.suppresses) suppressions.enter(arguments);
            }

            if (run) |held| return span_of(context, .{ .is_last = false, .run = held });
        }

        return null;
    }

    fn enter(suppressions: *Suppressions, arguments: TokenBounds) void {
        assert(arguments.start <= arguments.end);
        assert(suppressions.count <= depth_max);

        if (suppressions.count == depth_max) return;

        suppressions.lists[suppressions.count] = .{
            .items = .init(suppressions.context, arguments),
            .run = null,
        };

        suppressions.count += 1;
    }
};

pub const TokenBounds = struct {
    end: u32,
    start: u32,
};

const Items = struct {
    context: *const Context,
    cursor: u32,
    end: u32,

    fn init(context: *const Context, arguments: TokenBounds) Items {
        assert(arguments.start <= arguments.end);
        assert(arguments.end <= context.tokens.len);

        var items: Items = .{
            .context = context,
            .cursor = arguments.start,
            .end = arguments.end,
        };

        _ = items.next();

        return items;
    }

    fn next(items: *Items) ?TokenBounds {
        assert(items.cursor <= items.end);
        assert(items.end <= items.context.tokens.len);

        var depth: u32 = 0;
        var last: u32 = items.cursor;
        var start: ?u32 = null;

        for (items.context.tokens[items.cursor..items.end]) |token| {
            const position = items.cursor;

            items.cursor += 1;

            if (!Token.is_significant(token.kind)) continue;

            if (depth == 0) {
                if (token.is_punctuation(.comma)) break;
            }

            if (start == null) start = position;

            last = position;

            if (token.opens_a_group_or_block()) depth += 1;
            if (token.closes_a_group_or_block()) depth -|= 1;
        }

        return .{ .end = last + 1, .start = start orelse return null };
    }
};

const List = struct {
    items: Items,
    run: ?TokenBounds,
};

pub const attribute_word = "cfg_attr";
const depth_max: u32 = 16;
const suppressor_words = [_][]const u8{ "allow", "expect" };

pub fn arguments_of(
    context: *const Context,
    options: struct { closing_bracket: u32, name: u32 },
) ?TokenBounds {
    assert(options.name < options.closing_bracket);
    assert(options.closing_bracket < context.tokens.len);
    assert(std.mem.eql(u8, context.text(context.tokens[options.name]), attribute_word));

    const open = context.significant_after(options.name) orelse return null;
    if (open >= options.closing_bracket) return null;
    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close >= options.closing_bracket) return null;
    return .{ .end = close, .start = open + 1 };
}

pub fn holdings_of(context: *const Context, arguments: TokenBounds) Holdings {
    assert(arguments.start <= arguments.end);
    assert(arguments.end <= context.tokens.len);

    var held: Holdings = .{ .keeps = false, .suppresses = false };
    var lists: [depth_max]Items = undefined;
    var count: u32 = 1;

    lists[0] = .init(context, arguments);

    for (0..context.tokens.len) |_| {
        if (count == 0) break;

        const item = lists[count - 1].next() orelse {
            count -= 1;

            continue;
        };

        const nested = nested_in(context, item) orelse {
            const one = holdings_of_one(context, item);

            held.keeps = held.keeps or one.keeps;
            held.suppresses = held.suppresses or one.suppresses;

            continue;
        };

        if (count == depth_max) {
            held.keeps = true;

            continue;
        }

        lists[count] = .init(context, nested);
        count += 1;
    }

    return held;
}

fn holdings_of_one(context: *const Context, item: TokenBounds) Holdings {
    assert(item.start < item.end);
    assert(item.end <= context.tokens.len);

    const suppresses = opener_named(context, item, &suppressor_words) != null;

    return .{ .keeps = !suppresses, .suppresses = suppresses };
}

fn nested_in(context: *const Context, item: TokenBounds) ?TokenBounds {
    assert(item.start < item.end);
    assert(item.end <= context.tokens.len);

    const opener = opener_named(context, item, &.{attribute_word}) orelse return null;
    const closer = context.pairs.partner_of(opener) orelse return null;
    if (closer >= item.end) return null;
    return .{ .end = closer, .start = opener + 1 };
}

fn opener_named(
    context: *const Context,
    item: TokenBounds,
    comptime names: []const []const u8,
) ?u32 {
    comptime assert(names.len > 0);
    assert(item.start < item.end);

    const head = context.tokens[item.start];
    if (head.kind != .identifier) return null;
    if (!scan.word_in(names, context.text(head))) return null;

    const opener = context.significant_after(item.start) orelse return null;
    if (opener >= item.end) return null;
    if (!context.tokens[opener].is_punctuation(.paren_open)) return null;
    return opener;
}

fn span_of(
    context: *const Context,
    options: struct { is_last: bool, run: TokenBounds },
) Span {
    const run = options.run;
    const tokens = context.tokens;

    assert(run.start < run.end);
    assert(run.end < tokens.len);

    const start = tokens[run.start].offset;
    const stop = tokens[run.end - 1].end();

    if (options.is_last) {
        const comma = context.significant_before(run.start).?;

        assert(tokens[comma].is_punctuation(.comma));

        if (comma + 1 == run.start) {
            return Span.between(.{ .start = tokens[comma].offset, .stop = stop });
        }
    }

    const following = tokens[context.significant_after(run.end - 1).?];
    if (!following.is_punctuation(.comma)) return Span.between(.{ .start = start, .stop = stop });
    return Span.between(.{ .start = start, .stop = following.end() });
}
