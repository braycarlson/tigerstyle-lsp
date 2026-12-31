const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const testing = @import("../testing.zig");
const writes = @import("writes.zig");
const Arguments = @import("rust_arguments.zig");
const Context = @import("../context.zig");
const RustView = scylla.rust.View;

const Attributes = struct {
    first: u32,
    inner: bool,
};

const Branch = struct {
    holder: RustView,
    taken: RustView,
};

const Condition = struct {
    holds: bool,
    node: RustView,
};

const Predicate = struct {
    holds: bool,
    name: u32,
};

fn PendingType(comptime Item: type) type {
    return struct {
        count: u32,
        items: [pending_count_max]Item,

        const Pending = @This();
        const empty: Pending = .{ .count = 0, .items = undefined };

        fn add(pending: *Pending, item: Item) void {
            assert(pending.count <= pending_count_max);

            if (pending.count == pending_count_max) return;

            pending.items[pending.count] = item;
            pending.count += 1;

            assert(pending.count > 0);
        }

        fn take(pending: *Pending) ?Item {
            assert(pending.count <= pending_count_max);

            if (pending.count == 0) return null;

            pending.count -= 1;

            return pending.items[pending.count];
        }
    };
}

const all_word = "all";
const and_operator = "&&";
const ancestor_count_max: u32 = 256;
const any_word = "any";
const attribute_count_max: u32 = 16;
const attribute_marker = "#";
const configuration_word = "cfg";
const debug_word = "debug_assertions";
const group_step_count_max: u32 = 512;
const not_operator = "!";
const not_word = "not";
const operand_count_max: u32 = 16;
const or_operator = "||";
const pending_count_max: u32 = 32;
const step_count_max: u32 = 128;

pub fn strips_from_release(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const owner = writes.owner_at(context, context.tokens[index].offset) orelse return false;
    if (is_configured_in_a_macro(context, owner.rust, index)) return true;

    var current = owner.rust;
    var inner: ?RustView = null;

    for (0..ancestor_count_max) |_| {
        const holder = current.parent() orelse {
            return is_configured_from(context, .{ .first = token_first(context), .inner = true });
        };

        if (is_configured(context, current.token_start())) return true;
        if (is_configured_inside(context, current)) return true;

        if (inner) |taken| {
            if (guards_a_branch(context, &.{ .holder = current, .taken = taken })) return true;
        }

        inner = current;
        current = holder;
    }

    return false;
}

fn attribute_requires_debug(context: *const Context, open: u32) bool {
    assert(context.front.language == .rust);
    assert(context.tokens[open].is_punctuation(.bracket_open));

    const name = context.significant_after(open) orelse return false;

    return configuration_requires_debug(context, .{ .holds = true, .name = name });
}

fn condition_requires_debug(context: *const Context, first: Condition) bool {
    assert(context.front.language == .rust);
    assert(first.node.node < context.front.node_count());

    var pending: PendingType(Condition) = .empty;

    pending.add(first);

    for (0..step_count_max) |_| {
        const current = pending.take() orelse return false;
        const inner = current.node.child_first() orelse continue;

        switch (current.node.kind()) {
            .expr_binary => {
                const joint = if (current.holds) and_operator else or_operator;
                if (!is_followed_by(context, inner, joint)) continue;

                const right = current.node.child_at(1) orelse continue;

                pending.add(.{ .holds = current.holds, .node = inner });
                pending.add(.{ .holds = current.holds, .node = right });
            },
            .expr_group, .expr_paren => {
                pending.add(.{ .holds = current.holds, .node = inner });
            },
            .expr_macro => {
                const path = inner.child_first() orelse continue;
                const name = path.token_end() - 1;
                const configured: Predicate = .{ .holds = current.holds, .name = name };
                if (configuration_requires_debug(context, configured)) return true;
            },
            .expr_unary => {
                const operator = context.tokens[current.node.token_start()];
                if (!std.mem.eql(u8, context.text(operator), not_operator)) continue;

                pending.add(.{ .holds = !current.holds, .node = inner });
            },
            else => {},
        }
    }

    return false;
}

fn configuration_requires_debug(context: *const Context, configured: Predicate) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(configured.name < tokens.len);

    if (!std.mem.eql(u8, context.text(tokens[configured.name]), configuration_word)) return false;

    const next = context.significant_after(configured.name) orelse return false;
    const invoked = tokens[next].is_punctuation(.bang);
    const open = if (invoked) context.significant_after(next) orelse return false else next;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const name = context.significant_after(open) orelse return false;

    return predicate_requires_debug(context, .{ .holds = configured.holds, .name = name });
}

fn guards_a_branch(context: *const Context, branch: *const Branch) bool {
    const holder = branch.holder;
    const taken = branch.taken;

    assert(context.front.language == .rust);
    assert(holder.node < taken.node);

    const node = holder.child_first() orelse return false;
    if (node.node == taken.node) return false;

    const holds = switch (holder.kind()) {
        .expr_binary => both: {
            if (is_followed_by(context, node, and_operator)) break :both true;
            if (is_followed_by(context, node, or_operator)) break :both false;
            return false;
        },
        .expr_if, .expr_while => first: {
            const block = holder.child_at(1) orelse return false;

            break :first block.node == taken.node;
        },
        else => return false,
    };

    return condition_requires_debug(context, .{ .holds = holds, .node = node });
}

fn is_configured(context: *const Context, first: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(first <= tokens.len);

    var before = first;

    for (0..attribute_count_max) |_| {
        const close = if (before == 0) break else context.significant_before(before) orelse break;
        if (!tokens[close].is_punctuation(.bracket_close)) break;

        const open = context.pairs.open_of(close) orelse break;
        const marker = context.significant_before(open) orelse break;
        if (!std.mem.eql(u8, context.text(tokens[marker]), attribute_marker)) break;
        if (attribute_requires_debug(context, open)) return true;

        before = marker;
    }

    return is_configured_from(context, .{ .first = first, .inner = false });
}

fn is_configured_from(context: *const Context, attributes: Attributes) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(attributes.first <= tokens.len);

    var after = attributes.first;

    for (0..attribute_count_max) |_| {
        if (after + 2 >= tokens.len) return false;
        if (!std.mem.eql(u8, context.text(tokens[after]), attribute_marker)) return false;

        const is_inner = tokens[after + 1].is_punctuation(.bang);
        if (is_inner != attributes.inner) return false;

        const open = after + 1 + @intFromBool(is_inner);
        if (!tokens[open].is_punctuation(.bracket_open)) return false;
        if (attribute_requires_debug(context, open)) return true;

        const close = context.pairs.partner_of(open) orelse return false;

        assert(close > open);

        after = context.significant_after(close) orelse return false;
    }

    return false;
}

fn is_configured_in_a_macro(context: *const Context, macro: RustView, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(macro.node < context.front.node_count());

    if (macro.kind() != .macro) return false;
    if (is_configured(context, index)) return true;

    const first = macro.token_start();
    var cursor = index;

    for (0..group_step_count_max) |_| {
        if (cursor <= first) return false;

        cursor -= 1;

        const token = tokens[cursor];

        if (token.closes_a_group_or_block()) {
            cursor = context.pairs.open_of(cursor) orelse return false;
        } else if (token.opens_a_group_or_block()) {
            if (is_configured(context, cursor)) return true;
        } else {
            assert(cursor < index);
        }
    }

    return false;
}

fn is_configured_inside(context: *const Context, holder: RustView) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(holder.token_start() <= holder.token_end());

    if (holder.token_start() == holder.token_end()) return false;

    const close = holder.token_end() - 1;
    if (tokens[close].kind != .block_end) return false;

    const open = context.pairs.open_of(close) orelse return false;
    const first = context.significant_after(open) orelse return false;

    return is_configured_from(context, .{ .first = first, .inner = true });
}

fn is_followed_by(context: *const Context, operand: RustView, operator: []const u8) bool {
    assert(operator.len == 2);
    assert(operand.token_start() < operand.token_end());

    const after = context.significant_after(operand.token_end() - 1) orelse return false;

    return std.mem.startsWith(u8, context.source[context.tokens[after].offset..], operator);
}

fn predicate_requires_debug(context: *const Context, first: Predicate) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(first.name < tokens.len);

    var pending: PendingType(Predicate) = .empty;

    pending.add(first);

    for (0..step_count_max) |_| {
        const current = pending.take() orelse return false;
        const name = context.text(tokens[current.name]);

        if (std.mem.eql(u8, name, debug_word)) {
            if (current.holds) return true;

            continue;
        }

        const open = context.significant_after(current.name) orelse continue;
        if (!tokens[open].is_punctuation(.paren_open)) continue;

        var operands = Arguments.at(context, open) orelse continue;
        const negated = std.mem.eql(u8, name, not_word);
        const splitting = if (current.holds) all_word else any_word;
        const splits = negated or std.mem.eql(u8, name, splitting) or operands.count() == 1;
        if (!splits) continue;

        for (0..operand_count_max) |_| {
            const operand = operands.next() orelse break;

            pending.add(.{ .holds = current.holds != negated, .name = operand.start });
        }
    }

    return false;
}

fn token_first(context: *const Context) u32 {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(tokens.len > 0);

    if (tokens[0].kind != .comment) return 0;
    return context.significant_after(0) orelse 0;
}

test "an assertion that only a debug build compiles carries no release note" {
    for (guarded_items_test) |item| try expect_note(item, .{ .noted = false });
    for (shipped_items_test) |item| try expect_note(item, .{ .noted = true });

    inline for (guarded_statements_test) |body| {
        try expect_note("fn f(v: &mut Vec<u32>) { " ++ body ++ " }", .{ .noted = false });
    }

    inline for (shipped_statements_test) |body| {
        try expect_note("fn f(v: &mut Vec<u32>) { " ++ body ++ " }", .{ .noted = true });
    }
}

const guarded_items_test = [_][]const u8{
    "#[cfg(debug_assertions)] fn f(v: &mut Vec<u32>) { $ }",
    "#[inline]\n#[cfg(debug_assertions)]\n// why\n#[must_use]\nfn f(v: &mut Vec<u32>) { $ }",
    "#[cfg(debug_assertions)] mod m { fn f(v: &mut Vec<u32>) { $ } }",
    "#[cfg(debug_assertions)] impl Held { fn f(v: &mut Vec<u32>) { $ } }",
    "mod m { #![cfg(debug_assertions)] fn f(v: &mut Vec<u32>) { $ } }",
    "#![allow(dead_code)]\n#![cfg(debug_assertions)]\nfn f(v: &mut Vec<u32>) { $ }",
    "// why\n#![cfg(debug_assertions)]\nfn f(v: &mut Vec<u32>) { $ }",
    "fn f(v: &mut Vec<u32>) { #![cfg(debug_assertions)] $ }",
};

const guarded_statements_test = [_][]const u8{
    "#[cfg(debug_assertions)] { $ }",
    "#[cfg(debug_assertions)] $",
    "#[cfg(all(debug_assertions, not(miri)))] $",
    "#[cfg(all(unix, all(test, debug_assertions)))] $",
    "#[cfg(any(debug_assertions))] $",
    "#[cfg(not(any(miri, not(debug_assertions))))] $",
    "if cfg!(debug_assertions) { $ }",
    "if (core::cfg!(debug_assertions)) { $ }",
    "if cfg!(debug_assertions) && v.len() > 1 { $ }",
    "if v.len() > 1 && cfg!(debug_assertions) { $ }",
    "if cfg!(all(test, debug_assertions)) { $ }",
    "if !cfg!(debug_assertions) {} else { $ }",
    "if v.len() > 1 || cfg!(not(debug_assertions)) {} else { $ }",
    "if v.len() > 1 {} else if cfg!(debug_assertions) { $ }",
    "if cfg!(debug_assertions) { for _ in 0..2 { $ } }",
    "while cfg!(debug_assertions) { $ }",
    "let _ = cfg!(debug_assertions) && { $ true };",
    "let _ = !cfg!(debug_assertions) || { $ true };",
    "cfg_if! { if #[cfg(debug_assertions)] { $ } }",
    "run! { g(); #[cfg(debug_assertions)] $ }",
};

const shipped_items_test = [_][]const u8{
    "#[cfg(debug_assertions)] fn g() {} fn f(v: &mut Vec<u32>) { $ }",
    "#[cfg(not(debug_assertions))] fn f(v: &mut Vec<u32>) { $ }",
    "#[cfg_attr(debug_assertions, inline)] fn f(v: &mut Vec<u32>) { $ }",
    "#[cfg(feature = \"debug_assertions\")] fn f(v: &mut Vec<u32>) { $ }",
    "mod m { #![allow(debug_assertions)] fn f(v: &mut Vec<u32>) { $ } }",
    "#![allow(dead_code)] #[cfg(debug_assertions)] fn g() {} fn f(v: &mut Vec<u32>) { $ }",
    "mod m { #![allow(unused)] #[cfg(debug_assertions)] fn g() {} fn f(v: &mut Vec<u32>) { $ } }",
    "fn f(v: &mut Vec<u32>) { $ } fn g() { #![cfg(debug_assertions)] }",
};

const shipped_statements_test = [_][]const u8{
    "$",
    "#[cfg(any(debug_assertions, unix))] $",
    "#[cfg(all(unix, any(debug_assertions, unix)))] $",
    "#[cfg(not(all(debug_assertions, not(miri))))] $",
    "#[cfg(debug_assertions)] g(); $",
    "{ #[cfg(debug_assertions)] g(); $ }",
    "if cfg!(debug_assertions) || v.len() > 1 { $ }",
    "if cfg!(debug_assertions) {} else { $ }",
    "if !cfg!(debug_assertions) { $ }",
    "if cfg!(debug_assertions) == false { $ }",
    "if !cfg!(debug_assertions) && v.len() > 1 {} else { $ }",
    "if cfg!(debug_assertions) { g(); } $",
    "if g(cfg!(debug_assertions)) { $ }",
    "let _ = cfg!(debug_assertions) || { $ true };",
    "run! { if #[cfg(unix)] { $ } }",
    "run! { #[cfg(debug_assertions)] g(); $ }",
};

fn expect_note(source: []const u8, options: struct { noted: bool }) !void {
    var held: [512]u8 = undefined;

    assert(source.len > 0);
    assert(source.len < held.len / 2);

    const at = std.mem.findScalar(u8, source, '$').?;

    const text = try std.mem.print(&held, "{s}assert!(v.pop().is_some());{s}\n", .{
        source[0..at],
        source[at + 1 ..],
    });

    var findings = try testing.analyze(assert_side_effects, .rust, text);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    const noted = std.mem.find(u8, findings.message(0), "release builds") != null;
    if (noted != options.noted) std.debug.print("{s}\n", .{text});

    try std.testing.expectEqual(options.noted, noted);
}
