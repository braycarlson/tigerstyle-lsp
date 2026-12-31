const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_copies = @import("go_copies.zig");
const go_types = @import("../go_types.zig");
const naming_support = @import("support.zig");
const odin_copies = @import("odin_copies.zig");
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const OdinResolver = @import("../odin_resolver.zig");
const Reach = naming_support.Reach;
const RecentType = @import("../recent.zig").RecentType;
const SourceWrites = @import("source_writes.zig");
const Span = scylla.Span;
const View = scylla.View;

rows: RecentType(Source, Row),

const ValueCopies = @This();

pub const Copy = struct {
    after: u32,
    alias: u32,
    owner: View,
    value: View,
};

const Change = struct { name: Span, reach: Reach };

const Changes = struct {
    counts_parts: bool,
    references: Bindings.BindingReferences,

    fn next(changes: *Changes, context: *const Context) ?Change {
        assert(changes.references.remaining <= context.front.bindings().reference_count());

        for (0..changes.references.remaining + 1) |_| {
            const change = change_next(context, &changes.references) orelse return null;
            if (changes.counts_parts) return change;
            if (change.reach == .whole) return change;
        }

        return null;
    }
};

const Row = struct {
    after: u32,
    changes: Changes,
    has_changes: bool,
    passed: SourceWrites.Passed,
    pending: ?Change,
};

const Source = struct { binding: u32, counts_parts: bool };
pub const empty: ValueCopies = .{ .rows = .empty };

pub fn is_changed(copies: *ValueCopies, context: *const Context, copy: *const Copy) bool {
    assert(copy.after <= copy.owner.span().end());
    assert(copy.value.span().end() <= context.source.len);

    const reach = reach_most(context, copy.alias);
    if (reach == .whole) return true;

    const source = source_of(context, copy.value);

    if (source) |binding| {
        const whole: Source = .{ .binding = binding, .counts_parts = false };
        if (copies.source_changes(context, whole, copy)) return true;
    }

    if (reach == .nothing) {
        const binding = source orelse return false;
        const parts: Source = .{ .binding = binding, .counts_parts = true };
        if (!copies.source_changes(context, parts, copy)) return false;
    }

    return holds_a_value(context, copy.value);
}

fn change_next(context: *const Context, references: *Bindings.BindingReferences) ?Change {
    assert(context.front.language == .go or context.front.language == .odin);
    assert(references.remaining <= context.front.bindings().reference_count());

    for (0..references.remaining) |_| {
        const reference = references.next() orelse return null;
        if (reference.node >= context.front.node_count()) continue;

        const reach = switch (context.view(reference.node)) {
            .go => |held| go_copies.changes_through(context, held),
            .odin => |held| odin_copies.changes_through(&.{ .context = context }, held),
            .javascript, .python, .rust, .zig => unreachable,
        };

        if (reach != .nothing) return .{ .name = reference.name, .reach = reach };
    }

    return null;
}

fn holds_a_value(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    return switch (value) {
        .go => |held| go_copies.is_a_value(context, held),
        .odin => |held| odin_copies.is_a_value(&.{ .context = context }, held),
        .javascript, .python, .rust, .zig => false,
    };
}

fn reach_most(context: *const Context, binding: u32) Reach {
    assert(binding < context.front.bindings().count());

    var references = context.front.bindings().references_of(binding);
    var most: Reach = .nothing;

    for (0..references.remaining + 1) |_| {
        const change = change_next(context, &references) orelse return most;
        if (change.reach == .whole) return .whole;

        most = change.reach;
    }

    return most;
}

fn row_of(context: *const Context, source: Source) Row {
    assert(source.binding < context.front.bindings().count());

    var changes: Changes = .{
        .counts_parts = source.counts_parts,
        .references = context.front.bindings().references_of(source.binding),
    };

    const pending = changes.next(context);

    return .{
        .after = 0,
        .changes = changes,
        .has_changes = pending != null,
        .passed = .empty,
        .pending = pending,
    };
}

fn source_changes(
    copies: *ValueCopies,
    context: *const Context,
    source: Source,
    copy: *const Copy,
) bool {
    const bindings = context.front.bindings();

    assert(source.binding < bindings.count());
    assert(copy.after <= copy.owner.span().end());

    const row = copies.rows.find(source) orelse
        copies.rows.insert(source, row_of(context, source));

    const scope = bindings.at(source.binding).scope;
    if (bindings.scope_at(scope).class == .module) return row.has_changes;
    if (copy.after < row.after) row.* = row_of(context, source);

    row.after = copy.after;

    for (0..bindings.reference_count()) |_| {
        const change = row.pending orelse break;
        if (change.name.offset >= copy.after) break;

        row.passed.record(context, change.name.offset);
        row.pending = row.changes.next(context);
    }

    if (row.pending) |change| {
        if (change.name.end() <= copy.owner.span().end()) return true;
    }

    return row.passed.written_elsewhere(copy.owner);
}

fn source_of(context: *const Context, value: View) ?u32 {
    assert(value.span().end() <= context.source.len);

    return switch (value) {
        .go => |held| go_types.binding_of(context, held),
        .odin => |held| switch (OdinResolver.bound_at(&.{ .context = context }, held)) {
            .none, .several => null,
            .one => |binding| binding,
        },
        .javascript, .python, .rust, .zig => null,
    };
}

test {
    _ = @import("go_copies_test.zig");
    _ = @import("listed_aliases_test.zig");
    _ = @import("odin_copies_test.zig");
}
