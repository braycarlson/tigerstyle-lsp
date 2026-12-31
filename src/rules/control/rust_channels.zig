const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const RustResolver = @import("../rust_resolver.zig");
const RustView = scylla.rust.View;
const rust_origins = @import("../rust_origins.zig");
const scan = scylla.scan;
pub const Finding = enum { channel, other, unknown };
const constructor_modules = [_][]const u8{ "mpmc", "mpsc" };
const constructor_names = [_][]const u8{ "channel", "sync_channel" };
const receiver_index: u32 = 1;
const receiver_name = "Receiver";
const root_steps_max: u32 = 32;

pub fn iterated_by(resolver: *const RustResolver, method: u32) Finding {
    const context = resolver.context;

    assert(resolver.is_ready);
    assert(method < context.tokens.len);

    const name = context.view_at(.name, context.tokens[method].offset) orelse return .unknown;
    const call = name.rust.parent() orelse return .unknown;
    if (call.kind() != .expr_method_call) return .unknown;

    const receiver = call.child_first() orelse return .unknown;
    return found_in(resolver, receiver);
}

pub fn ranged_over(resolver: *const RustResolver, anchor: u32) Finding {
    const context = resolver.context;

    assert(resolver.is_ready);
    assert(anchor < context.tokens.len);

    const loop = context.view_at(.loop, context.tokens[anchor].offset) orelse return .unknown;
    if (loop.rust.kind() != .expr_for_loop) return .unknown;

    const count = loop.rust.children().count();
    if (count < 3) return .unknown;

    const body = loop.rust.child_at(count - 1) orelse return .unknown;
    if (body.kind() != .block) return .unknown;

    const iterated = loop.rust.child_at(count - 2) orelse return .unknown;
    return found_in(resolver, iterated);
}

fn found_in(resolver: *const RustResolver, expression: RustView) Finding {
    assert(resolver.is_ready);
    assert(expression.kind().is_node());

    const unknown: Finding = if (reads_a_member(expression)) .unknown else .other;
    const origin = rust_origins.origin_of(resolver, expression) orelse return unknown;

    if (origin.is_type()) {
        if (origin.members.count > 0) return unknown;

        const is_channel = switch (rust_origins.type_of(resolver, &origin)) {
            .foreign => |foreign| std.mem.eql(u8, foreign.path.last(), receiver_name),
            .other, .parameter, .record => false,
        };

        return if (is_channel) .channel else .other;
    }

    if (makes_a_receiver(resolver, &origin)) return .channel;
    return if (origin.members.count > 0) unknown else .other;
}

fn makes_a_receiver(resolver: *const RustResolver, origin: *const rust_origins.Origin) bool {
    assert(resolver.is_ready);
    assert(!origin.is_type());

    if (origin.node.kind() != .expr_call) return false;
    if (origin.members.count != 1) return false;

    const member = origin.members.last() orelse return false;
    if (member != .index) return false;
    if (member.index != receiver_index) return false;

    const callee = origin.node.child_first() orelse return false;
    if (callee.kind() != .expr_path) return false;

    var path = resolver.path_named(callee) orelse return false;

    path.space = .value;

    const made = switch (resolver.resolve(&path)) {
        .foreign => |foreign| foreign,
        .declared, .items, .member, .module, .value => return false,
    };

    if (!scan.word_in(&constructor_names, made.last())) return false;
    if (made.qualifier()) |module| return scan.word_in(&constructor_modules, module);

    for (constructor_modules) |module| {
        if (resolver.imports_all_of(module)) return true;
    }

    return false;
}

fn reads_a_member(expression: RustView) bool {
    assert(expression.kind().is_node());

    var current = expression;

    for (0..root_steps_max) |_| {
        switch (current.kind()) {
            .expr_field => return true,
            .expr_group, .expr_paren, .expr_reference => {
                current = current.children().last() orelse return false;
            },
            else => return false,
        }
    }

    return false;
}
