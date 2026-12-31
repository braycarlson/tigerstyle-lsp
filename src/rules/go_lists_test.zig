const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const GoLists = @import("go_lists.zig");
const GoView = scylla.go.View;
const Form = enum { assigned, declared, declared_without_values, declared_with_a_type };
const list_count: u32 = 16;
const name_count_max: u32 = 6;
const query_count: u32 = 40;
const round_count: u32 = 100;

fn text_of(context: *const Context, node: ?GoView) []const u8 {
    if (node) |view| assert(view.index() < context.front.node_count());

    const view = node orelse return "";

    return view.text(context.source);
}

fn written(gpa: std.mem.Allocator, random: std.Random) ![]u8 {
    assert(list_count > 0);
    assert(name_count_max > 1);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\nfunc run() {\n");

    for (0..list_count) |list| {
        const form = random.enumValue(Form);
        const count = random.intRangeAtMost(u32, 1, name_count_max);
        const value_count = if (random.boolean()) count else 1;

        try source.appendSlice(gpa, if (form == .assigned) "\t" else "\tvar ");

        for (0..count) |index| {
            if (index > 0) try source.appendSlice(gpa, ", ");

            try source.print(gpa, "name_in_list_{d}_{d}", .{ list, index });
        }

        try source.appendSlice(gpa, switch (form) {
            .assigned => " := ",
            .declared => " = ",
            .declared_with_a_type => " T = ",
            .declared_without_values => " T\n",
        });

        if (form == .declared_without_values) continue;

        for (0..value_count) |index| {
            if (index > 0) try source.appendSlice(gpa, ", ");

            try source.print(gpa, "value_of_list(name_{d}, {d})", .{ list, index });
        }

        try source.appendSlice(gpa, "\n");
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

fn expect_the_plain_scan(context: *const Context, row: *GoLists.Row, name: GoView) !void {
    assert(name.kind() == .ident);

    const statement = name.parent().?;
    const equals = statement.token_first(.equal) orelse
        statement.token_first(.colon_equal) orelse
        statement.token_end();

    var children = statement.children();
    var name_count: u32 = 0;
    var place: u32 = 0;
    var typed: ?GoView = null;
    var values: [name_count_max]GoView = undefined;
    var value_count: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.token_start() > equals) {
            values[value_count] = child;
            value_count += 1;
        } else if (child.text(context.source)[0] == 'T') {
            typed = child;
        } else {
            if (child.index() == name.index()) place = name_count;

            name_count += 1;
        }
    }

    try std.testing.expectEqualStrings(text_of(context, typed), text_of(context, row.typed));

    if (typed != null) return;

    const found = row.place_of(name).?;
    const wanted: ?GoView = if (value_count == name_count) values[place] else null;

    try std.testing.expectEqual(place, found.index);
    try std.testing.expectEqual(name_count, found.name_count);
    try std.testing.expectEqual(values[0].index(), found.first.index());
    try std.testing.expectEqualStrings(text_of(context, wanted), text_of(context, found.value));
}

test "TIGER-1897 a remembered go list gives each name the value of a plain scan" {
    const gpa = std.testing.allocator;
    var random_source: std.Random.DefaultPrng = .init(1897);
    const random = random_source.random();

    for (0..round_count) |_| {
        const source = try written(gpa, random);
        defer gpa.free(source);

        var fixture: testing.Fixture = undefined;
        try fixture.init(.go, source);
        defer fixture.deinit();

        const context = &fixture.context;
        var names: std.ArrayList(GoView) = .empty;
        defer names.deinit(gpa);

        for (0..context.front.node_count()) |node| {
            const view = context.view(@intCast(node)).go;
            if (view.kind() != .ident) continue;

            switch (view.parent().?.kind()) {
                .assign_stmt, .value_spec => {},
                else => continue,
            }

            if (view.text(source)[0] == 'n') try names.append(gpa, view);
        }

        const lists = context.go_lists().?;

        for (names.items) |name| {
            try expect_the_plain_scan(context, lists.row_of(name), name);
        }

        for (0..query_count) |_| {
            const name = names.items[random.uintLessThan(u32, @intCast(names.items.len))];

            try expect_the_plain_scan(context, lists.row_of(name), name);
        }
    }
}
