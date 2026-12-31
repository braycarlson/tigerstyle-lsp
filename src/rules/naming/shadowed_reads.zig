const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const naming_support = @import("support.zig");
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const NameChains = @import("../name_chains.zig");
const RecentType = @import("../recent.zig").RecentType;

rows: RecentType(u32, Row),

const ShadowedReads = @This();

pub const Query = struct {
    after: u32,
    alias: u32,
    name: []const u8,
    source: ?u32,
};

const Budget = struct {
    remaining: u32,

    fn take(budget: *Budget, count: u32) bool {
        assert(count > 0);
        assert(budget.remaining <= macro_token_count_max);

        if (count > budget.remaining) return false;

        budget.remaining -= count;

        return true;
    }
};

const Meaning = enum { absent, another, source };

const Row = struct {
    after: u32,
    candidates: NameChains.Candidates,
    name: []const u8,
    pending: ?u32,

    fn start(context: *const Context, name: []const u8) Row {
        assert(context.front.language == .rust);
        assert(name.len > 0);

        var row: Row = .{
            .after = 0,
            .candidates = context.names().bindings_named(name),
            .name = name,
            .pending = null,
        };

        row.advance(context);

        return row;
    }

    fn advance(row: *Row, context: *const Context) void {
        const bindings = context.front.bindings();

        assert(row.name.len > 0);

        row.pending = null;

        for (0..bindings.count()) |_| {
            const index = row.candidates.next() orelse break;
            const held = bindings.at(index);

            switch (held.class) {
                .local, .parameter => {},
                else => continue,
            }

            if (!std.mem.eql(u8, context.span_text(held.name), row.name)) continue;

            row.pending = index;

            break;
        }

        if (row.pending) |index| assert(index < bindings.count());
    }

    fn sweep(row: *Row, context: *const Context, after: u32) void {
        const bindings = context.front.bindings();

        assert(row.after <= after);
        assert(after <= context.source.len);

        for (0..bindings.count() + 1) |_| {
            const index = row.pending orelse break;
            if (bindings.at(index).name.offset >= after) break;

            row.advance(context);
        }

        row.after = after;
    }
};

const Shadowing = struct { alias: u32, binding: u32 };
const Site = struct { offset: u32, scope: u32 };
const Stretch = struct { end: u32, from: u32 };
const macro_token_count_max: u32 = 1024;
const shadow_count_max: u32 = 64;
pub const empty: ShadowedReads = .{ .rows = .empty };

pub fn any(reads: *ShadowedReads, context: *const Context, query: *const Query) bool {
    const bindings = context.front.bindings();

    assert(query.alias < bindings.count());
    assert(query.name.len > 0);

    var references = bindings.references_of(query.alias);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (is_shadowed(context, query, &reference)) return true;
    }

    if (context.front.language != .rust) return false;
    return reads.any_in_a_macro(context, query);
}

fn any_in_a_macro(reads: *ShadowedReads, context: *const Context, query: *const Query) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);
    assert(query.after <= context.source.len);

    const first = binding_first(context, query.name) orelse return false;
    const row = reads.rows.find(first) orelse
        reads.rows.insert(first, .start(context, query.name));

    if (query.after < row.after) row.* = .start(context, query.name);

    row.sweep(context, query.after);

    const end = scope_end(context, bindings.at(query.alias).scope);
    var budget: Budget = .{ .remaining = macro_token_count_max };
    var shadows = row.*;

    for (0..shadow_count_max) |_| {
        const index = shadows.pending orelse return false;
        if (bindings.at(index).name.offset >= end) return false;

        const shadowing: Shadowing = .{ .alias = query.alias, .binding = index };
        if (reaches_a_macro(context, shadowing, &budget)) return true;

        shadows.advance(context);
    }

    return true;
}

fn binding_first(context: *const Context, name: []const u8) ?u32 {
    const bindings = context.front.bindings();

    assert(name.len > 0);

    var candidates = context.names().bindings_named(name);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse return null;

        assert(index < bindings.count());

        if (std.mem.eql(u8, context.span_text(bindings.at(index).name), name)) return index;
    }

    return null;
}

fn holds_a_using(bindings: Bindings, scope: u32) bool {
    assert(scope < bindings.scope_count());

    return switch (bindings) {
        .odin => |semantic| semantic.scope_slice()[scope].dynamic,
        else => false,
    };
}

fn is_shadowed(
    context: *const Context,
    query: *const Query,
    reference: *const Bindings.Reference,
) bool {
    const bindings = context.front.bindings();

    assert(reference.scope < bindings.scope_count());
    assert(reference.name.end() <= context.source.len);

    const declared_in = bindings.at(query.alias).scope;
    var is_within = true;
    var scopes = bindings.scopes_from(reference.scope);

    for (0..bindings.scope_count()) |_| {
        const scope = scopes.next() orelse return false;
        const site: Site = .{ .offset = reference.name.offset, .scope = scope };

        switch (meaning_at(context, query, site)) {
            .absent => {},
            .another => return true,
            .source => return false,
        }

        if (scope == declared_in) is_within = false;
        if (!holds_a_using(bindings, scope)) continue;
        if (is_within) return true;
        if (query.source == null) return false;
    }

    return false;
}

fn meaning_at(context: *const Context, query: *const Query, site: Site) Meaning {
    const bindings = context.front.bindings();

    assert(site.offset < context.source.len);
    assert(site.scope < bindings.scope_count());

    const holds_a_whole_scope = naming.is_script(context);

    var candidate = bindings.binding_newest(
        site.scope,
        &.{ .name = query.name, .source = context.source },
    );

    if (holds_a_whole_scope) {
        if (query.source) |source| {
            if (bindings.at(source).scope == site.scope) return .source;
        }
    }

    for (0..shadow_count_max) |_| {
        const index = candidate orelse return .absent;
        if (index == query.source) return .source;

        if (names_a_variable(bindings.at(index).class)) {
            if (holds_a_whole_scope) return .another;
            if (naming_support.visible_from(context, index) <= site.offset) return .another;
        }

        candidate = bindings.binding_older(
            index,
            &.{ .name = query.name, .source = context.source },
        );
    }

    return .another;
}

fn names_a_variable(class: Bindings.Class) bool {
    return switch (class) {
        .constant, .function, .local, .parameter => true,
        .field, .import, .method, .other, .type, .variant => false,
    };
}

fn reaches_a_macro(context: *const Context, shadowing: Shadowing, budget: *Budget) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);
    assert(shadowing.alias < bindings.count());
    assert(shadowing.binding < bindings.count());

    const name = context.span_text(bindings.at(shadowing.alias).name);
    var namesakes = context.names().bindings_after(shadowing.alias);
    var open = stretch_of(context, shadowing.binding);

    for (0..shadow_count_max) |_| {
        const index = namesakes.next() orelse {
            return stands_in_a_macro(context, name, open, budget);
        };

        const held = bindings.at(index);
        if (!budget.take(1)) return true;
        if (!names_a_variable(held.class)) continue;
        if (!std.mem.eql(u8, context.span_text(held.name), name)) continue;

        const renamed = stretch_of(context, index);
        if (renamed.from >= open.end) return stands_in_a_macro(context, name, open, budget);
        if (renamed.end <= open.from) continue;

        const before: Stretch = .{ .end = renamed.from, .from = open.from };
        if (stands_in_a_macro(context, name, before, budget)) return true;

        open.from = renamed.end;
    }

    return true;
}

fn stands_in_a_macro(
    context: *const Context,
    name: []const u8,
    stretch: Stretch,
    budget: *Budget,
) bool {
    assert(name.len > 0);
    assert(stretch.end <= context.source.len);

    if (stretch.from >= stretch.end) return false;
    if (context.macro_openers.overflowed) return true;

    const ceiling = context.lexer_index_from(stretch.end);
    var floor = context.lexer_index_from(stretch.from);

    for (0..macro_token_count_max) |_| {
        const open = context.macro_openers.opener_first(
            .{ .ceiling = ceiling, .floor = floor },
        ) orelse return false;

        const close = context.pairs.partner_of(open) orelse return true;

        assert(close > open);

        if (!budget.take(close - open)) return true;

        for (context.tokens[open + 1 .. close]) |token| {
            const text = context.text(token);

            switch (token.kind) {
                .identifier => if (std.mem.eql(u8, text, name)) return true,
                .string => if (std.mem.find(u8, text, name) != null) return true,
                else => {},
            }
        }

        floor = close;
    }

    return true;
}

fn stretch_of(context: *const Context, binding: u32) Stretch {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);
    assert(binding < bindings.count());

    const held = bindings.at(binding);

    return .{
        .end = scope_end(context, held.scope),
        .from = @max(held.name.end(), naming_support.visible_from(context, binding)),
    };
}

fn scope_end(context: *const Context, scope: u32) u32 {
    const bindings = context.front.bindings();

    assert(scope < bindings.scope_count());

    const node = bindings.scope_at(scope).node;
    const holds_the_file = node >= context.front.node_count();

    const end: u32 = if (holds_the_file)
        @intCast(context.source.len)
    else
        context.view(node).span().end();

    assert(end <= context.source.len);

    return end;
}

test {
    _ = @import("shadowed_reads_test.zig");
}
