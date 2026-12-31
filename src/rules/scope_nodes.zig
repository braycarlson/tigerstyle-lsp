const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Chains = @import("../linter.zig").Chains;
const Front = scylla.Front;

chains: Chains,
front: ?*const Front,

const ScopeNodes = @This();

pub const Scopes = struct {
    candidates: Chains.Candidates,
    front: *const Front,
    node: u32,

    pub fn next(scopes: *Scopes) ?u32 {
        const bindings = scopes.front.bindings();

        assert(scopes.candidates.remaining <= bindings.scope_count());
        assert(scopes.node < scopes.front.node_count());

        for (0..scopes.candidates.remaining) |_| {
            const scope = scopes.candidates.next() orelse return null;
            if (bindings.scope_at(scope).node == scopes.node) return scope;
        }

        return null;
    }
};

pub fn init(gpa: std.mem.Allocator, scope_count_max: u32) std.mem.Allocator.Error!ScopeNodes {
    assert(scope_count_max > 0);

    const scopes: ScopeNodes = .{ .chains = try .init(gpa, scope_count_max), .front = null };

    assert(scopes.chains.links.len == scope_count_max);

    return scopes;
}

pub fn deinit(scopes: *ScopeNodes, gpa: std.mem.Allocator) void {
    assert(scopes.chains.links.len > 0);

    scopes.chains.deinit(gpa);
    scopes.* = undefined;
}

pub fn reset(scopes: *ScopeNodes) void {
    scopes.front = null;

    assert(scopes.chains.links.len > 0);
}

pub fn ensure(scopes: *ScopeNodes, front: *const Front) void {
    const bindings = front.bindings();

    assert(bindings.scope_count() <= scopes.chains.links.len);

    if (scopes.front) |held| {
        assert(held == front);

        return;
    }

    const count = bindings.scope_count();

    scopes.chains.clear(count);

    for (1..count + 1) |behind| {
        const scope: u32 = @intCast(count - behind);

        scopes.chains.link(.{ .index = scope, .slot = slot_of(bindings.scope_at(scope).node) });
    }

    scopes.front = front;
}

pub fn first(scopes: *const ScopeNodes, node: u32) ?u32 {
    assert(scopes.front != null);
    assert(node < scopes.front.?.node_count());

    var found = scopes.opened_by(node);

    return found.next();
}

pub fn opened_by(scopes: *const ScopeNodes, node: u32) Scopes {
    const front = scopes.front.?;

    assert(node < front.node_count());

    return .{
        .candidates = scopes.chains.candidates(slot_of(node)),
        .front = front,
        .node = node,
    };
}

fn slot_of(node: u32) u32 {
    assert(node < std.math.maxInt(u32));

    const slot = node % Chains.head_count;

    assert(slot < Chains.head_count);

    return slot;
}
