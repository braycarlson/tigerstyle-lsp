const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Chains = @import("../linter.zig").Chains;
const Fact = scylla.Front.Fact;
const Front = scylla.Front;

chains: Chains,
front: ?*const Front,
names: Chains,

const BindingFacts = @This();

pub const Facts = struct {
    binding: u32,
    candidates: Chains.Candidates,
    rows: []const Fact,

    pub fn next(facts: *Facts) ?*const Fact {
        assert(facts.candidates.remaining <= facts.rows.len);

        for (0..facts.candidates.remaining) |_| {
            const fact = &facts.rows[facts.candidates.next() orelse return null];
            if (fact.binding.unwrap().? == facts.binding) return fact;
        }

        return null;
    }
};

pub const Named = struct {
    candidates: Chains.Candidates,
    front: *const Front,
    name: []const u8,

    pub fn next(named_facts: *Named) ?*const Fact {
        const front = named_facts.front;
        const rows = front.facts();

        assert(named_facts.candidates.remaining <= rows.len);

        for (0..named_facts.candidates.remaining) |_| {
            const fact = &rows[named_facts.candidates.next() orelse return null];
            if (std.mem.eql(u8, name_of(front, fact), named_facts.name)) return fact;
        }

        return null;
    }
};

pub fn init(gpa: std.mem.Allocator, fact_count_max: u32) std.mem.Allocator.Error!BindingFacts {
    assert(fact_count_max > 0);

    var chains: Chains = try .init(gpa, fact_count_max);
    errdefer chains.deinit(gpa);

    assert(chains.links.len == fact_count_max);

    return .{ .chains = chains, .front = null, .names = try .init(gpa, fact_count_max) };
}

pub fn deinit(facts: *BindingFacts, gpa: std.mem.Allocator) void {
    assert(facts.chains.links.len == facts.names.links.len);

    facts.names.deinit(gpa);
    facts.chains.deinit(gpa);
    facts.* = undefined;
}

pub fn reset(facts: *BindingFacts) void {
    facts.front = null;

    assert(facts.chains.links.len > 0);
}

pub fn ensure(facts: *BindingFacts, front: *const Front) void {
    const rows = front.facts();

    assert(rows.len <= facts.chains.links.len);

    if (facts.front) |held| {
        assert(held == front);

        return;
    }

    const count: u32 = @intCast(rows.len);

    facts.chains.clear(count);
    facts.names.clear(count);

    for (1..count + 1) |behind| {
        const row: u32 = @intCast(count - behind);
        const fact = &rows[row];
        const name = name_of(front, fact);

        if (name.len > 0) facts.names.link(.{ .index = row, .slot = slot_named(name) });

        if (fact.binding.unwrap()) |binding| {
            facts.chains.link(.{ .index = row, .slot = slot_of(binding) });
        }
    }

    facts.front = front;
}

pub fn named(facts: *const BindingFacts, name: []const u8) Named {
    assert(facts.front != null);
    assert(name.len > 0);

    return .{
        .candidates = facts.names.candidates(slot_named(name)),
        .front = facts.front.?,
        .name = name,
    };
}

pub fn of(facts: *const BindingFacts, binding: u32) Facts {
    const front = facts.front.?;

    assert(binding < front.bindings().count());

    return .{
        .binding = binding,
        .candidates = facts.chains.candidates(slot_of(binding)),
        .rows = front.facts(),
    };
}

fn name_of(front: *const Front, fact: *const Fact) []const u8 {
    assert(fact.local.end() <= front.source.len);
    assert(fact.specifier.end() <= front.source.len);

    if (fact.local.length > 0) return fact.local.text(front.source);
    return fact.specifier.text(front.source);
}

fn slot_named(name: []const u8) u32 {
    assert(name.len > 0);

    const slot = std.hash.Fnv1a_32.hash(name) % Chains.head_count;

    assert(slot < Chains.head_count);

    return slot;
}

fn slot_of(binding: u32) u32 {
    assert(binding < std.math.maxInt(u32));

    const slot = binding % Chains.head_count;

    assert(slot < Chains.head_count);

    return slot;
}
