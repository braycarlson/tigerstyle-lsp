const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Front = scylla.Front;
const Semantic = scylla.python.Semantic;
const StaticAllocator = scylla.StaticAllocator;

front: ?*const Front,
scopes: []bool,

const DiscardReads = @This();

const Nesting = struct {
    ancestor: u32,
    scope: u32,

    fn holds(nesting: Nesting, semantic: *const Semantic) bool {
        assert(nesting.scope < semantic.scope_count());
        assert(nesting.ancestor < semantic.scope_count());

        if (nesting.ancestor == 0) return true;

        var current = nesting.scope;

        for (0..semantic.scope_count()) |_| {
            if (current == nesting.ancestor) return true;
            if (current <= nesting.ancestor) return false;

            const parent = semantic.scope_at(current).parent;
            if (parent >= semantic.scope_count()) return false;

            assert(parent < current);

            current = parent;
        }

        return false;
    }
};

pub const discard_name = "_";

pub fn init(gpa: std.mem.Allocator, scope_count_max: u32) std.mem.Allocator.Error!DiscardReads {
    assert(scope_count_max > 0);

    const scopes = try StaticAllocator.reserve(bool, gpa, scope_count_max);

    assert(scopes.len == scope_count_max);

    return .{ .front = null, .scopes = scopes };
}

pub fn deinit(reads: *DiscardReads, gpa: std.mem.Allocator) void {
    assert(reads.scopes.len > 0);

    StaticAllocator.release(bool, gpa, reads.scopes);
    reads.* = undefined;
}

pub fn reset(reads: *DiscardReads) void {
    reads.front = null;

    assert(reads.scopes.len > 0);
}

pub fn ensure(reads: *DiscardReads, front: *const Front) void {
    const semantic = front.bindings().python;

    assert(front.language == .python);
    assert(semantic.scope_count() <= reads.scopes.len);

    if (reads.front) |held| {
        assert(held == front);

        return;
    }

    @memset(reads.scopes[0..semantic.scope_count()], false);

    for (semantic.reference_slice()) |*reference| {
        if (reference.context != .load) continue;
        if (!std.mem.eql(u8, reference.name.text(front.source), discard_name)) continue;

        reads.mark(semantic, reference);
    }

    reads.front = front;
}

fn mark(
    reads: *DiscardReads,
    semantic: *const Semantic,
    reference: *const Semantic.Reference,
) void {
    assert(reads.front == null);
    assert(reference.scope < semantic.scope_count());

    var current = reference.scope;

    for (0..semantic.scope_count()) |_| {
        if (is_bound_inside(semantic, reference, current)) return;

        reads.scopes[current] = true;

        const parent = semantic.scope_at(current).parent;
        if (parent >= semantic.scope_count()) return;

        assert(parent < current);

        current = parent;
    }
}

fn is_bound_inside(
    semantic: *const Semantic,
    reference: *const Semantic.Reference,
    scope: u32,
) bool {
    assert(scope < semantic.scope_count());

    const bound = switch (reference.resolution) {
        .bound => |found| found,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const outer: Nesting = .{ .ancestor = scope, .scope = semantic.at(bound).scope };

    assert(outer.scope < semantic.scope_count());

    if (outer.scope == outer.ancestor) return false;
    return outer.holds(semantic);
}

pub fn from_outside(reads: *const DiscardReads, scope: u32) bool {
    assert(reads.front != null);
    assert(scope < reads.front.?.bindings().scope_count());

    return reads.scopes[scope];
}
