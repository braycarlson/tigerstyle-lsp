const std = @import("std");
const assert = std.debug.assert;
const Context = @import("../context.zig");
const Fixture = @import("../testing.zig").Fixture;
const Namesakes = @import("namesakes.zig");

const Holder = union(enum) {
    any,
    none,
    owner: []const u8,
    spelled_out,
};

const class_names = [_][]const u8{ "Held", "Kept", "Last", "held.Kept", "held::Last" };
const function_count: u32 = 48;
const function_names = [_][]const u8{ "first", "last", "size", "size_of" };

fn write_source(random: std.Random, source: *std.ArrayList(u8)) !void {
    const gpa = std.testing.allocator;

    assert(source.items.len == 0);

    for (0..function_count) |_| {
        const class = random.uintLessThan(u64, class_names.len + 1);
        const name = function_names[random.uintLessThan(u64, function_names.len)];

        if (class == class_names.len) {
            try source.print(gpa, "fn {s}(size: u32) {{}}\n", .{name});
        } else {
            const owner = class_names[class];

            try source.print(gpa, "impl {s} {{ fn {s}(&self) {{}} }}\n", .{ owner, name });
        }
    }
}

fn is_held(context: *const Context, row: u32, holder: *const Holder) bool {
    const functions = context.tables.functions();

    assert(row < functions.len);

    const container = functions[row].container;

    return switch (holder.*) {
        .any => true,
        .none => container == null,
        .owner => |name| {
            const text = context.span_text(container orelse return false);

            return std.mem.eql(u8, text, name);
        },
        .spelled_out => {
            const text = context.span_text(container orelse return false);

            return std.mem.findAny(u8, text, ".:") != null;
        },
    };
}

fn expect_rows(namesakes: *const Namesakes, name: []const u8, holder: *const Holder) !u32 {
    assert(name.len > 0);

    if (holder.* == .owner) assert(holder.owner.len > 0);

    const context = namesakes.context;
    const functions = context.tables.functions();
    const range = namesakes.named(name);

    const rows = namesakes.rows_in(switch (holder.*) {
        .any => range,
        .none => namesakes.unheld(range),
        .owner => |owner| namesakes.owned_by(range, owner),
        .spelled_out => namesakes.spelled_out(range),
    });

    var expected: u32 = 0;
    var found: u32 = 0;

    assert(range.count() > 0);

    for (functions, 0..) |*function, position| {
        const row: u32 = @intCast(position);
        if (!std.mem.eql(u8, context.span_text(function.name), name)) continue;
        if (!is_held(context, row, holder)) continue;

        try std.testing.expect(std.mem.findScalar(u32, rows, row) != null);

        expected += 1;
    }

    for (rows, 0..) |row, position| {
        try std.testing.expectEqualStrings(name, context.span_text(functions[row].name));
        try std.testing.expectEqual(position, std.mem.findScalar(u32, rows, row));

        if (is_held(context, row, holder)) found += 1;
    }

    try std.testing.expectEqual(expected, found);

    if (holder.* != .owner) try std.testing.expectEqual(expected, rows.len);

    return found;
}

test "the functions of a name and a container are the ones that a scan of all functions finds" {
    var random: std.Random.DefaultPrng = .init(1892);
    var held_count: u32 = 0;

    for (0..8) |_| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(std.testing.allocator);

        try write_source(random.random(), &source);

        var fixture: Fixture = undefined;
        try fixture.init(.rust, source.items);
        defer fixture.deinit();

        const context = &fixture.context;
        const functions = context.tables.functions();
        var order: [function_count]u32 = undefined;
        const namesakes: Namesakes = .init(context, order[0..functions.len]);

        try std.testing.expectEqual(function_count, functions.len);
        try std.testing.expectEqual(0, namesakes.named("absent").count());

        for (function_names) |name| {
            if (namesakes.named(name).count() == 0) continue;

            _ = try expect_rows(&namesakes, name, &.any);
            _ = try expect_rows(&namesakes, name, &.none);
            _ = try expect_rows(&namesakes, name, &.spelled_out);

            for (class_names) |class| {
                held_count += try expect_rows(&namesakes, name, &.{ .owner = class });
            }
        }
    }

    try std.testing.expect(held_count > 200);
}
