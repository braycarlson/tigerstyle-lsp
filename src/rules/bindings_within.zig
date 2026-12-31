const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("context.zig");
const NameChains = @import("name_chains.zig");
const NamedTokens = @import("named_tokens.zig");
const Span = scylla.Span;

candidates: NameChains.Candidates,
context: *const Context,
offset: u32,
tokens: NamedTokens.Tokens,

const BindingsWithin = @This();

pub fn of(context: *const Context, name: []const u8, span: Span) BindingsWithin {
    assert(name.len > 0);
    assert(span.end() <= context.source.len);

    return .{
        .candidates = context.names().bindings_none(),
        .context = context,
        .offset = span.offset,
        .tokens = context.identifiers(name, span),
    };
}

pub fn next(within: *BindingsWithin) ?u32 {
    const bindings = within.context.front.bindings();

    assert(within.offset < within.context.source.len);

    for (0..within.tokens.rows.len + 1) |_| {
        for (0..within.candidates.remaining) |_| {
            const index = within.candidates.next() orelse break;
            const name = bindings.at(index).name;
            if (name.offset != within.offset) continue;
            if (name.length == within.tokens.name.len) return index;
        }

        const token = within.tokens.next() orelse return null;

        within.offset = within.context.tokens[token].offset;
        within.candidates = within.context.names().bindings_at(within.offset);
    }

    return null;
}
