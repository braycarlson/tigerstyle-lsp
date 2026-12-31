const std = @import("std");
const assert = std.debug.assert;
const rust_values = @import("rust_values.zig");
const scylla = @import("scylla");
const scan = scylla.scan;
const RustResolver = @import("rust_resolver.zig");
const RustView = scylla.rust.View;
const Held = rust_values.Held;
const References = rust_values.References;

count: u32 = 0,
has_copy_implementation: bool,
held: [receivers_max]Held = undefined,
resolver: *const RustResolver,
spelled: Spelled,

const RustReceivers = @This();
pub const Match = enum { exact, named };
pub const Place = struct { is_certain: bool, position: u32 };
pub const Position = union(enum) { at: Place, never, unknown };
pub const Query = struct { match: Match, method: RustView };
pub const Receiver = struct { has_copy_implementation: bool, value: RustView };
const Spelled = enum { borrow, other, part };

const Taken = struct {
    is_lent: bool,
    references: References,
    target: ?RustView,

    fn is_met_by(taken: *const Taken, held: *const References) bool {
        const wanted = &taken.references;
        if (taken.target != null) return held.equals(wanted);
        if (held.count < wanted.count) return false;
        return held.outer(wanted.count).equals(wanted);
    }
};

const TakenBy = union(enum) { absent, concealed, shown: Taken };
const copy_name = "Copy";
const parentheses_max: u32 = 8;
const place_steps_max: u32 = 16;
const positions_per_step: u32 = 3;
const receivers_max: u32 = 16;
const self_names = [_][]const u8{ "self", "Self" };

pub fn held_at(receivers: *const RustReceivers, position: u32) *const Held {
    const step = @divTrunc(position, positions_per_step);

    assert(step < receivers.count);
    assert(receivers.count <= receivers_max);

    return &receivers.held[step];
}

pub fn of(resolver: *const RustResolver, receiver: *const Receiver) ?RustReceivers {
    assert(resolver.is_ready);
    assert(receiver.value.kind().is_node());

    var receivers: RustReceivers = .{
        .has_copy_implementation = receiver.has_copy_implementation,
        .resolver = resolver,
        .spelled = spelled_as(resolver, receiver.value),
    };

    var current = rust_values.held_by(resolver, receiver.value) orelse return null;

    for (0..receivers_max) |_| {
        receivers.held[receivers.count] = current;
        receivers.count += 1;
        current = rust_values.dereferenced(resolver, current, 1) orelse break;
    }

    assert(receivers.count > 0);

    return receivers;
}

pub fn position_of(receivers: *const RustReceivers, query: *const Query) Position {
    assert(receivers.count > 0);
    assert(query.method.kind().is_node());

    const taken = switch (taken_by(receivers.resolver, query.method)) {
        .absent => return .never,
        .concealed => return .unknown,
        .shown => |shown| shown,
    };

    var is_met = false;

    for (receivers.slice(), 0..) |*held, step| {
        if (!receivers.is_taken(held, &taken, query.match)) continue;

        const reached: u32 = @intCast(step);
        const position = reached * positions_per_step;

        if (taken.is_met_by(&held.references)) return .{ .at = .{
            .is_certain = receivers.is_certain_at(reached, &taken),
            .position = position,
        } };

        is_met = true;

        if (taken.references.count == 0) continue;

        const lent: Taken = .{
            .is_lent = taken.is_lent,
            .references = taken.references.inner(1),
            .target = taken.target,
        };

        const mutable = taken.references.mutable & 1;
        if (!lent.is_met_by(&held.references)) continue;

        if (mutable == 1) {
            if (receivers.is_shared_before(reached)) continue;
        }

        return .{ .at = .{
            .is_certain = receivers.is_certain_lent(reached, &taken),
            .position = position + 1 + mutable,
        } };
    }

    return if (is_met) .never else .unknown;
}

pub fn slice(receivers: *const RustReceivers) []const Held {
    assert(receivers.count <= receivers_max);

    return receivers.held[0..receivers.count];
}

fn is_certain_at(receivers: *const RustReceivers, step: u32, taken: *const Taken) bool {
    assert(step < receivers.count);
    assert(taken.references.count <= receivers.held[step].references.count);

    if (step == 0) return true;
    if (receivers.held[step - 1].references.count == 0) return true;
    return taken.is_lent and receivers.spelled != .borrow;
}

fn is_certain_lent(receivers: *const RustReceivers, step: u32, taken: *const Taken) bool {
    assert(step < receivers.count);
    assert(taken.references.count > 0);

    const held = &receivers.held[step];

    if (held.references.count > 0) return false;

    if (taken.is_lent) {
        if (receivers.spelled != .borrow) return true;
        return step == 0 or receivers.held[step - 1].references.count == 0;
    }

    if (taken.references.mutable & 1 == 1) return false;
    if (receivers.is_copied(held.node)) return false;
    if (receivers.spelled == .part) return true;

    for (receivers.held[0..step]) |*before| {
        if (before.references.count > 0) return true;
    }

    return false;
}

fn is_copied(receivers: *const RustReceivers, node: RustView) bool {
    const resolver = receivers.resolver;

    assert(resolver.is_ready);
    assert(node.kind().is_node());

    if (receivers.has_copy_implementation) return true;

    const declared = rust_values.declared_by(resolver, node) orelse return true;
    var attributes = declared.children_of(.attribute);

    for (0..attributes.remaining) |_| {
        const attribute = attributes.next() orelse break;
        const text = attribute.text(resolver.context.source);
        if (std.mem.find(u8, text, copy_name) != null) return true;
    }

    return false;
}

fn is_lent_by(resolver: *const RustResolver, field: RustView) bool {
    assert(resolver.is_ready);
    assert(field.kind() == .expr_field);

    var current = field;

    for (0..place_steps_max) |_| {
        current = current.child_first() orelse return false;

        if (rust_values.held_by(resolver, current)) |held| {
            if (held.references.count > 0) return true;
        }

        switch (current.kind()) {
            .expr_field, .expr_group, .expr_paren => {},
            .expr_index => return true,
            .expr_unary => {
                const text = current.text(resolver.context.source);
                if (!std.mem.startsWith(u8, text, "*")) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn is_shared_before(receivers: *const RustReceivers, step: u32) bool {
    assert(step < receivers.count);
    assert(receivers.count <= receivers_max);

    for (receivers.held[0..step]) |*held| {
        const is_shared = held.references.count > 0 and held.references.mutable & 1 == 0;
        if (is_shared) return true;
    }

    return false;
}

fn is_taken(
    receivers: *const RustReceivers,
    held: *const Held,
    taken: *const Taken,
    match: Match,
) bool {
    const resolver = receivers.resolver;
    const target = taken.target orelse return true;

    assert(target.kind().category() == .type);

    switch (match) {
        .exact => return rust_values.is_same_type(resolver, &.{
            .annotation = target,
            .value = held.node,
        }),
        .named => {
            const name = rust_values.name_of(resolver, held.node) orelse return false;
            const wanted = rust_values.name_of(resolver, target) orelse return false;
            return std.mem.eql(u8, name, wanted);
        },
    }
}

fn spelled_as(resolver: *const RustResolver, value: RustView) Spelled {
    assert(resolver.is_ready);
    assert(value.kind().is_node());

    var current = value;

    for (0..parentheses_max) |_| {
        switch (current.kind()) {
            .expr_field => return if (is_lent_by(resolver, current)) .part else .other,
            .expr_index => return .part,
            .expr_group, .expr_paren => current = current.children().last() orelse return .other,
            .expr_reference => return .borrow,
            else => return .other,
        }
    }

    return .other;
}

fn taken_by(resolver: *const RustResolver, method: RustView) TakenBy {
    assert(resolver.is_ready);
    assert(method.kind().is_node());

    const signature = method.child_first_of(.signature) orelse return .concealed;
    const receiver = signature.child_first_of(.receiver) orelse return .absent;
    const annotation = RustResolver.child_typed(receiver) orelse return .concealed;
    const is_lent = annotation.kind() == .type_reference;

    const implementor = resolver.implementor_at(receiver.span().offset) orelse {
        const written = rust_values.annotated(resolver, annotation);
        const name = written.node.text(resolver.context.source);
        if (!scan.word_in(&self_names, name)) return .concealed;

        return .{ .shown = .{
            .is_lent = is_lent,
            .references = written.references,
            .target = null,
        } };
    };

    const target = rust_values.annotated(resolver, implementor).node;
    const held = rust_values.received(resolver, receiver) orelse return .concealed;
    const is_own = rust_values.is_same_type(resolver, &.{
        .annotation = target,
        .value = held.node,
    });

    if (!is_own) return .concealed;

    const is_open = rust_values.is_parameter(resolver, target);

    return .{ .shown = .{
        .is_lent = is_lent,
        .references = held.references,
        .target = if (is_open) null else target,
    } };
}
