const std = @import("std");
const assert = std.debug.assert;
const Context = @import("../context.zig");
const TokenRange = Context.TokenRange;

close: u32,
context: *const Context,
first: u32,
open: u32,

const RustArguments = @This();
const argument_count_max: u32 = 64;
const closure_bar = "|";

pub fn at(context: *const Context, open: u32) ?RustArguments {
    assert(context.front.language == .rust);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const close = context.pairs.partner_of(open) orelse return null;

    return .{ .close = close, .context = context, .first = open + 1, .open = open };
}

pub fn borrowed(arguments: *const RustArguments) ?TokenRange {
    assert(arguments.open < arguments.close);

    var rest = arguments.*;

    for (0..argument_count_max) |_| {
        const argument = rest.next() orelse return null;
        if (borrows_exclusively(arguments.context, argument)) return argument;
    }

    return null;
}

pub fn borrows_exclusively(context: *const Context, argument: TokenRange) bool {
    const tokens = context.tokens;

    assert(argument.start < argument.end);
    assert(argument.end <= tokens.len);

    if (argument.end - argument.start < 2) return false;
    if (!tokens[argument.start].is_punctuation(.ampersand)) return false;
    return tokens[argument.start + 1].is_keyword(.mutable);
}

pub fn count(arguments: *const RustArguments) u32 {
    assert(arguments.open < arguments.close);

    var held: u32 = 0;
    var rest = arguments.*;

    for (0..argument_count_max) |_| {
        if (rest.next() == null) break;

        held += 1;
    }

    assert(held <= argument_count_max);

    return held;
}

pub fn next(arguments: *RustArguments) ?TokenRange {
    assert(arguments.open < arguments.first);
    assert(arguments.close < arguments.context.tokens.len);

    const first = arguments.first;
    if (first >= arguments.close) return null;

    const start = after_closure_parameters(arguments.context, .{
        .end = arguments.close,
        .start = first,
    });

    const last = arguments.context.pairs.argument_end(start, .{
        .first = arguments.open,
        .last = arguments.close,
    });

    assert(first <= last);
    assert(last <= arguments.close);

    arguments.first = last + 1;

    if (first == last) return null;
    return .{ .end = last, .start = first };
}

pub fn nth(arguments: *const RustArguments, ordinal: u32) ?TokenRange {
    assert(arguments.open < arguments.close);

    if (ordinal >= argument_count_max) return null;

    var rest = arguments.*;

    for (0..ordinal) |_| {
        if (rest.next() == null) return null;
    }

    return rest.next();
}

fn after_closure_parameters(context: *const Context, argument: TokenRange) u32 {
    const tokens = context.tokens;

    assert(argument.start < argument.end);
    assert(argument.end <= tokens.len);

    const bar: u32 = for (argument.start..argument.end) |position| {
        if (tokens[position].kind != .keyword) return argument.start;
        if (tokens[position].is_keyword(.lambda)) break @intCast(position);
    } else return argument.start;

    if (!std.mem.eql(u8, context.text(tokens[bar]), closure_bar)) return argument.start;

    for (bar + 1..argument.end) |position| {
        const index: u32 = @intCast(position);
        if (!std.mem.eql(u8, context.text(tokens[index]), closure_bar)) continue;
        if (context.pairs.depth_of(index) == context.pairs.depth_of(bar)) return index;
    }

    return argument.start;
}
