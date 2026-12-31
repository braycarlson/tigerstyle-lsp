const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const support = @import("../support.zig");
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const NameChains = @import("../name_chains.zig");
const RecentType = @import("../recent.zig").RecentType;
const RustWrites = @import("rust_writes.zig");
const View = scylla.View;

files: RecentType(u32, u32),
rows: RecentType(Key, Row),

const SourceWrites = @This();
pub const Query = struct { after: u32, owner: View };

pub const Reading = union(enum) {
    once,
    resumed: *SourceWrites,

    pub fn moves(reading: Reading, context: *const Context, binding: u32, query: Query) bool {
        assert(binding < context.front.bindings().count());
        assert(query.after <= context.source.len);

        return switch (reading) {
            .once => moves_once(context, binding, query),
            .resumed => |held| held.moves_later(context, &.{ .binding = binding }, query),
        };
    }
};

pub const Source = union(enum) {
    binding: u32,
    name: []const u8,
};

pub const Passed = struct {
    elsewhere: ?Swept,
    latest: ?Swept,

    pub const empty: Passed = .{ .elsewhere = null, .latest = null };

    pub fn record(passed: *Passed, context: *const Context, offset: u32) void {
        assert(offset < context.source.len);

        const function = context.function_at(offset) orelse return;
        const swept: Swept = .{ .function = function.index(), .offset = offset };

        if (passed.latest) |latest| {
            assert(latest.offset <= swept.offset);

            if (latest.function != swept.function) passed.elsewhere = latest;
        }

        passed.latest = swept;
    }

    pub fn written_elsewhere(passed: *const Passed, owner: View) bool {
        const latest = passed.latest orelse return false;

        assert(owner.index() < owner.node_count());

        const opens = owner.span().offset;
        if (latest.offset < opens) return false;
        if (latest.function != owner.index()) return true;

        const elsewhere = passed.elsewhere orelse return false;

        assert(elsewhere.function != owner.index());

        return elsewhere.offset >= opens;
    }
};

const Key = union(enum) {
    binding: u32,
    reference: u32,
};

const References = union(enum) {
    bound: Bindings.BindingReferences,
    unresolved: struct { candidates: NameChains.Candidates, name: []const u8 },

    fn next(references: *References, context: *const Context) ?Bindings.Reference {
        switch (references.*) {
            .bound => |*held| return held.next(),
            .unresolved => |*held| {
                assert(held.name.len > 0);

                const bindings = context.front.bindings();

                for (0..bindings.reference_count()) |_| {
                    const reference = bindings.reference_at(held.candidates.next() orelse break);
                    if (reference.resolution == .bound) continue;
                    if (!std.mem.eql(u8, context.span_text(reference.name), held.name)) continue;
                    return reference;
                }
            },
        }

        return null;
    }
};

const Row = struct {
    after: u32,
    passed: Passed,
    pending: ?Write,
    references: References,

    fn start(context: *const Context, source: *const Source) Row {
        assert(context.source.len <= std.math.maxInt(u32));

        var row: Row = .{
            .after = 0,
            .passed = .empty,
            .pending = null,
            .references = switch (source.*) {
                .binding => |binding| .{ .bound = context.front.bindings().references_of(binding) },
                .name => |name| .{ .unresolved = .{
                    .candidates = context.names().references_named(name),
                    .name = name,
                } },
            },
        };

        row.pending = row.write_next(context);

        assert(row.passed.latest == null);

        return row;
    }

    fn sweep(row: *Row, context: *const Context, after: u32) void {
        assert(row.after <= after);
        assert(after <= context.source.len);

        for (0..context.front.bindings().reference_count()) |_| {
            const write = row.pending orelse break;
            if (write.offset >= after) break;

            if (context.front.language != .rust) row.passed.record(context, write.offset);

            row.pending = row.write_next(context);
        }

        row.after = after;

        if (row.pending) |write| assert(write.offset >= after);
    }

    fn write_next(row: *Row, context: *const Context) ?Write {
        assert(context.source.len <= std.math.maxInt(u32));

        for (0..context.front.bindings().reference_count()) |_| {
            const reference = row.references.next(context) orelse return null;

            assert(reference.name.end() <= context.source.len);

            if (!writes(context, &reference)) continue;
            return .{ .end = reference.name.end(), .offset = reference.name.offset };
        }

        return null;
    }
};

const Swept = struct { function: u32, offset: u32 };
const Write = struct { end: u32, offset: u32 };
const anywhere: u32 = std.math.maxInt(u32);
pub const empty: SourceWrites = .{ .files = .empty, .rows = .empty };

pub fn file_write_last(held: *SourceWrites, context: *const Context, binding: u32) u32 {
    assert(binding < context.front.bindings().count());
    assert(context.source.len <= std.math.maxInt(u32));

    const last = held.files.find(binding) orelse
        held.files.insert(binding, file_last(context, binding));

    return last.*;
}

pub fn moves_later(
    held: *SourceWrites,
    context: *const Context,
    source: *const Source,
    query: Query,
) bool {
    assert(query.after <= context.source.len);
    assert(query.owner.index() < context.front.node_count());

    const key = key_of(context, source) orelse return false;
    const row = held.rows.find(key) orelse held.rows.insert(key, .start(context, source));

    if (query.after < row.after) row.* = .start(context, source);

    row.sweep(context, query.after);

    if (row.pending) |write| {
        if (write.end <= query.owner.span().end()) return true;
    }

    if (context.front.language == .rust) return false;
    return row.passed.written_elsewhere(query.owner);
}

pub fn moves_once(context: *const Context, binding: u32, query: Query) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());
    assert(query.after <= context.source.len);

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (!writes(context, &reference)) continue;

        const moved = support.runs_after(context, .{
            .after = query.after,
            .name = reference.name,
            .owner = query.owner,
        });

        if (moved) return true;
    }

    return false;
}

pub fn writes(context: *const Context, reference: *const Bindings.Reference) bool {
    assert(reference.name.length > 0);
    assert(reference.name.end() <= context.source.len);

    if (reference.is_store) return !naming.python_deletes(context, reference.node);
    if (context.front.language != .rust) return false;
    return RustWrites.is_target(context, reference.node);
}

fn file_last(context: *const Context, binding: u32) u32 {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const held = bindings.at(binding);
    const name = context.mangled_text(held.name);
    const redeclares = context.conventions.bindings_outlive_blocks or naming.is_script(context);
    var last: u32 = 0;
    var upcoming: ?u32 = if (redeclares)
        bindings.binding_newest(held.scope, &.{ .name = name, .source = context.source })
    else
        binding;

    assert(held.name.offset < anywhere);

    for (0..bindings.count()) |_| {
        const index = upcoming orelse break;
        if (is_stored(bindings, index)) return anywhere;

        const other = bindings.at(index);

        const rebinds = context.front.language == .python and
            index != binding and
            other.class == .local;

        if (rebinds) {
            if (context.function_at(other.name.offset) != null) return anywhere;

            last = @max(last, other.name.offset);
        }

        upcoming = if (redeclares)
            bindings.binding_older(index, &.{ .name = name, .source = context.source })
        else
            null;
    }

    return last;
}

fn is_stored(bindings: Bindings, binding: u32) bool {
    assert(binding < bindings.count());

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;

        assert(reference.name.length > 0);

        if (reference.is_store) return true;
    }

    return false;
}

fn key_of(context: *const Context, source: *const Source) ?Key {
    const bindings = context.front.bindings();

    switch (source.*) {
        .binding => |binding| {
            assert(binding < bindings.count());

            return .{ .binding = binding };
        },
        .name => |name| {
            assert(name.len > 0);

            var candidates = context.names().references_named(name);

            for (0..bindings.reference_count()) |_| {
                const index = candidates.next() orelse return null;
                const reference = bindings.reference_at(index);

                if (std.mem.eql(u8, context.span_text(reference.name), name)) {
                    return .{ .reference = index };
                }
            }
        },
    }

    return null;
}
