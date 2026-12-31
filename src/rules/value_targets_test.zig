const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const value_targets = @import("value_targets.zig");
const Context = @import("context.zig");
const Language = scylla.Language;
const View = scylla.View;

const Listing = struct {
    kinds: [value_count_max]Kind,
    language: Language,
    positions: [value_count_max]u32,
    target_count: u32,
    value_count: u32,

    fn drawn(random: std.Random, language: Language) Listing {
        assert(language == .go or language == .odin);

        const target_count = random.intRangeAtMost(u32, 1, value_count_max);

        var listing: Listing = .{
            .kinds = undefined,
            .language = language,
            .positions = undefined,
            .target_count = target_count,
            .value_count = 0,
        };

        var filled: u32 = 0;

        for (0..target_count) |_| {
            if (filled == target_count) break;

            const drawn_kind = random.enumValue(Kind);
            const expands = drawn_kind == .pair and language == .odin;
            const width: u32 = if (expands) 2 else 1;
            const fits = filled + width <= target_count;
            const kind: Kind = if (fits) drawn_kind else .name;

            listing.kinds[listing.value_count] = kind;
            listing.positions[listing.value_count] = filled;
            listing.value_count += 1;
            filled += if (fits) width else 1;
        }

        assert(filled == target_count);

        return listing;
    }

    fn is_certain(listing: *const Listing, index: u32) bool {
        assert(index < listing.value_count);

        if (listing.value_count == listing.target_count) return true;

        const before = for (listing.kinds[0..index]) |kind| {
            if (kind == .pair) break true;
        } else false;

        const from_here = for (listing.kinds[index..listing.value_count]) |kind| {
            if (kind == .pair) break true;
        } else false;

        return !(before and from_here);
    }

    fn written(listing: *const Listing, gpa: std.mem.Allocator, is_typed: bool) ![]u8 {
        assert(listing.target_count > 0);

        var source: std.ArrayList(u8) = .empty;
        errdefer source.deinit(gpa);

        const is_go = listing.language == .go;

        try source.appendSlice(gpa, "package p\n\n");
        try source.appendSlice(gpa, if (is_go) "func run() {\n\t" else "run :: proc() {\n\t");

        const is_a_go_specification = is_go and is_typed;
        if (is_a_go_specification) try source.appendSlice(gpa, "var ");

        for (0..listing.target_count) |index| {
            if (index > 0) try source.appendSlice(gpa, ", ");

            try source.print(gpa, "a{d}", .{index});
        }

        const typed = if (is_go) " int = " else ": int = ";

        try source.appendSlice(gpa, if (is_typed) typed else " := ");

        for (listing.kinds[0..listing.value_count], 0..) |kind, index| {
            if (index > 0) try source.appendSlice(gpa, ", ");

            switch (kind) {
                .literal => try source.print(gpa, "{d}", .{index}),
                .name => try source.print(gpa, "v{d}", .{index}),
                .pair => try source.print(gpa, "f{d}()", .{index}),
            }
        }

        try source.appendSlice(gpa, "\n}\n");

        return source.toOwnedSlice(gpa);
    }
};

const Bound = value_targets.Bound;
const Kind = enum { literal, name, pair };
const bound_count_max: u32 = 64;
const round_count: u32 = 400;
const statement_count: u32 = 4;
const value_count_max: u32 = 8;

fn bounds_in(context: *const Context, bounds: *[bound_count_max]Bound) []Bound {
    var count: u32 = 0;

    for (0..context.front.node_count()) |node| {
        const value = context.view(@intCast(node));
        const parent = value.parent() orelse continue;
        if (!value_targets.holds_a_list(parent)) continue;
        if (parent.child_first().?.index() == value.index()) continue;

        bounds[count] = .{ .parent = parent, .value = value };
        count += 1;
    }

    assert(count > 0);

    return bounds[0..count];
}

fn declaration_in(context: *const Context) View {
    for (0..context.front.node_count()) |node| {
        const view = context.view(@intCast(node));
        if (!value_targets.holds_a_list(view)) continue;

        if (view.as_declaration() == null) continue;
        if (std.mem.eql(u8, context.front_text(view.token_start()), "a0")) return view;
    }

    unreachable;
}

fn expect_the_plain_scan(context: *const Context, bound: *const Bound) !void {
    var children = bound.parent.children();
    var operator: ?u32 = null;
    var place: ?u32 = null;
    var pairs: [bound_count_max]bool = undefined;
    var target_count: u32 = 0;
    var targets: [bound_count_max]View = undefined;
    var token_end = bound.parent.token_start();
    var value_count: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        for (token_end..child.token_start()) |position| {
            const text = context.front_text(@intCast(position));
            if (std.mem.eql(u8, text, "=")) operator = @intCast(position);
            if (std.mem.eql(u8, text, ":=")) operator = @intCast(position);
        }

        token_end = child.token_end();

        if (operator == null) {
            targets[target_count] = child;
            target_count += 1;
        } else {
            if (child.index() == bound.value.index()) place = value_count;

            pairs[value_count] = std.mem.endsWith(u8, child.text(context.source), "f()");
            value_count += 1;
        }
    }

    const index = place orelse {
        try std.testing.expectEqual(null, value_targets.variable_of(context, bound));
        try std.testing.expect(!value_targets.follows_a_value(context, bound));

        return;
    };

    const expands_before = std.mem.findScalar(bool, pairs[0..index], true) != null;
    const expands_after = std.mem.findScalar(bool, pairs[index + 1 .. value_count], true) != null;
    const is_shifted = bound.parent == .odin and expands_before and !expands_after;
    const shifted = if (is_shifted) target_count -| (value_count - index) else index;
    const position = @max(index, shifted);
    const name = if (position < target_count) targets[position].token_start() else null;

    try std.testing.expectEqual(name, value_targets.name_of(context, bound));
    try std.testing.expectEqual(name, value_targets.variable_of(context, bound));
    try std.testing.expectEqual(index > 0, value_targets.follows_a_value(context, bound));
}

fn lists_written(gpa: std.mem.Allocator, random: std.Random, language: Language) ![]u8 {
    assert(language == .go or language == .odin);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    const is_go = language == .go;

    try source.appendSlice(gpa, "package p\n\n");
    try source.appendSlice(gpa, if (is_go) "func run() {\n" else "run :: proc() {\n");

    for (0..statement_count) |_| {
        const target_count = random.intRangeAtMost(u32, 1, value_count_max);
        const value_count = random.intRangeAtMost(u32, 1, value_count_max);

        try source.append(gpa, '\t');

        for (0..target_count) |index| {
            if (index > 0) try source.appendSlice(gpa, ", ");

            try source.print(gpa, "a{d}", .{index});
        }

        try source.appendSlice(gpa, if (random.boolean()) " := " else " = ");

        for (0..value_count) |index| {
            if (index > 0) try source.appendSlice(gpa, ", ");
            if (random.uintLessThan(u32, 4) == 0) try source.appendSlice(gpa, "/* , */ ");

            try source.appendSlice(gpa, switch (random.enumValue(Kind)) {
                .literal => if (is_go) "func() {}" else "proc() {}",
                .name => "held",
                .pair => "f()",
            });
        }

        try source.append(gpa, '\n');
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

test "TIGER-1896 the values of a list take the targets of a plain scan in any order" {
    const gpa = std.testing.allocator;
    var random_source: std.Random.DefaultPrng = .init(1896);
    const random = random_source.random();

    for (0..round_count) |round| {
        const source = try lists_written(gpa, random, if (round % 2 == 0) .go else .odin);
        defer gpa.free(source);

        errdefer std.debug.print("{s}\n", .{source});

        var fixture: testing.Fixture = undefined;
        try fixture.init(if (round % 2 == 0) .go else .odin, source);
        defer fixture.deinit();

        const context = &fixture.context;
        var buffer: [bound_count_max]Bound = undefined;
        const bounds = bounds_in(context, &buffer);

        if (round % 4 >= 2) random.shuffle(Bound, bounds);

        for (bounds) |*bound| try expect_the_plain_scan(context, bound);
    }
}

test "TIGER-1897 each value of a list takes the name that its place gives it" {
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(1897);

    for (0..round_count) |round| {
        const language: Language = if (round % 2 == 0) .go else .odin;
        const listing: Listing = .drawn(random.random(), language);
        const source = try listing.written(gpa, random.random().boolean());
        defer gpa.free(source);

        errdefer std.debug.print("{s}\n", .{source});

        var fixture: testing.Fixture = undefined;
        try fixture.init(language, source);
        defer fixture.deinit();

        const context = &fixture.context;
        const statement = declaration_in(context);
        var pairs = value_targets.Pairs.of(statement).?;

        for (0..listing.value_count) |index| {
            const pair = pairs.next().?;
            const place: u32 = @intCast(index);

            try std.testing.expectEqual(listing.is_certain(place), pair.name != null);

            const name = pair.name orelse continue;
            const named = try std.fmt.parseInt(u32, context.front_text(name)[1..], 10);

            try std.testing.expectEqual(listing.positions[index], named);

            try std.testing.expectEqual(
                pair.name,
                value_targets.variable_of(
                    context,
                    &.{ .parent = statement, .value = pair.value },
                ),
            );
        }

        const beyond = pairs.next();

        try std.testing.expectEqual(null, beyond);
    }
}
