const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const Category = scylla.View.Category;
const Front = scylla.Front;
const Language = scylla.Language;
const NamedNodes = @import("../linter.zig").NamedNodes;
const Place = NamedNodes.Place;
const Query = NamedNodes.Query;
const View = scylla.View;

const Case = struct {
    language: Language,
    named_count: u32,
    source: []const u8,
};

const Named = struct {
    category: Category,
    inside_function: bool,
    name: []const u8,
    node: u32,
    owner: u32,
    parent: u32,

    fn matches(named: *const Named, query: *const Query) bool {
        assert(named.name.len > 0);
        assert(query.name.len > 0);

        if (named.category != query.category) return false;

        const placed = switch (query.place) {
            .anywhere => true,
            .module => !named.inside_function,
            .owner => |wanted| named.owner == wanted,
            .parent => |wanted| named.parent == wanted,
        };

        if (!placed) return false;

        return switch (query.spelling) {
            .exact => std.mem.eql(u8, named.name, query.name),
            .unquoted => std.mem.eql(u8, bare(named.name), bare(query.name)),
        };
    }
};

const categories = [_]Category{ .declaration, .function, .@"struct" };
const chain_count: u32 = 40;
const named_count_max: u32 = 64;
const quotes = "\"'";
const source_bytes_max: u32 = 1 << 12;

const cases = [_]Case{
    .{
        .language = .go,
        .named_count = 12,
        .source =
        \\package shapes
        \\
        \\type Size struct {
        \\    width int
        \\    Size int
        \\}
        \\
        \\type Side = Size
        \\
        \\var width, height = 1, 2
        \\
        \\const (
        \\    side = 1
        \\    Side2 = 2
        \\)
        \\
        \\func (size Size) width(height int) int {
        \\    width := height
        \\    var side = width
        \\    return side
        \\}
        \\
        \\func side() {}
        \\
        ,
    },
    .{
        .language = .javascript,
        .named_count = 13,
        .source =
        \\class Side {
        \\  width = 1;
        \\  static height = 2;
        \\  side() { const width = 3; }
        \\}
        \\const width = 1, height = 2;
        \\export const side = () => width;
        \\function width2() { function side() {} let height; return { side }; }
        \\const { a, b } = side();
        \\const Named = class Side {};
        \\
        ,
    },
    .{
        .language = .odin,
        .named_count = 6,
        .source =
        \\package shapes
        \\
        \\Size :: struct {
        \\    width: int,
        \\    height: int,
        \\}
        \\
        \\width : int = 1
        \\side :: proc(height: int) -> int {
        \\    width := height
        \\    return width
        \\}
        \\
        \\height :: 2
        \\
        ,
    },
    .{
        .language = .python,
        .named_count = 28,
        .source =
        \\Side = int
        \\Side: type = str
        \\type = Side
        \\match = case = 1
        \\(width) = 2
        \\if Side:
        \\    Side = float
        \\    class Size:
        \\        pass
        \\else:
        \\    def width(): pass
        \\class Size:
        \\    Side = 1
        \\    if Side:
        \\        Side = 2
        \\        def side(self): pass
        \\    class Size:
        \\        Side = 3
        \\        def side(self):
        \\            Side = 4
        \\            class Size:
        \\                Side = 5
        \\                Size = 6
        \\    side = lambda self: (Side := 7)
        \\def side(Side, width=lambda: (Side := 8)):
        \\    Side = 9
        \\    def side(): Side = 10
        \\    class Side: side = 11
        \\    return Side
        \\async def match(): global width; width = 12
        \\
        ,
    },
    .{
        .language = .rust,
        .named_count = 16,
        .source =
        \\type Side = u32;
        \\const WIDTH: u32 = 1;
        \\static side: u32 = 2;
        \\struct Size { width: u32, side: Side }
        \\enum Shape { Side, Size { side: u32 } }
        \\impl Size {
        \\    const WIDTH: u32 = 3;
        \\    fn side(&self) -> u32 { let side = 4; side }
        \\}
        \\trait Side2 { type Side; fn side(&self); }
        \\mod side { pub fn side() { let (a, b) = (1, 2); let WIDTH = |side| side; } }
        \\
        ,
    },
    .{
        .language = .typescript,
        .named_count = 17,
        .source =
        \\type Side = string;
        \\export type Size<T> = T;
        \\interface Shape { side: Side; Size(): void }
        \\enum Kind { Side, Size = 2 }
        \\class Size2 { side: Side = 'a'; width?: number; Side(): void {} }
        \\function side(): void { type Side = number; const Size: Side = 1; }
        \\namespace Inner { export type Side = boolean; export const side = 1; }
        \\const side2 = (Side: number): number => { const side = Side; return side; };
        \\
        ,
    },
    .{
        .language = .typescript,
        .named_count = 12,
        .source =
        \\interface Shape { "side"(): void; 'width': number; side(): void; Size(): void }
        \\abstract class Size { abstract "side"(): void; "width" = 1; width = 2; side(): void {} }
        \\declare function width(): void;
        \\export function width(): void;
        \\export declare function side(): void;
        \\
        ,
    },
    .{
        .language = .zig,
        .named_count = 26,
        .source =
        \\const Side = u32;
        \\var side: Side = 1;
        \\const Size = struct {
        \\    width: u32,
        \\    @"side": Side,
        \\    const Whole = @This();
        \\    const Side2 = enum { side, @"width" };
        \\    fn side2(self: Whole) u32 {
        \\        const width = self.width;
        \\        return width;
        \\    }
        \\};
        \\const Shape = union(enum) {
        \\    size: Size,
        \\    const Whole = @This();
        \\    fn width(self: Whole) void {
        \\        var side3: u32 = 1;
        \\        const Size2 = struct { width: u32 };
        \\        const a, const b = .{ side3, Size2 };
        \\        _ = .{ self, a, b };
        \\        side3 = 2;
        \\    }
        \\};
        \\fn width() void {}
        \\fn @"side"() void {}
        \\extern fn height(Side: u32) void;
        \\
        ,
    },
};

fn bare(name: []const u8) []const u8 {
    assert(name.len > 0);

    const held = std.mem.trimStart(u8, name, "@");
    const inner = std.mem.trim(u8, held, quotes);

    assert(inner.len > 0);

    return inner;
}

fn collect(front: *const Front, rows: *[named_count_max]Named) []const Named {
    assert(front.node_count() > 0);

    var count: u32 = 0;

    for (0..front.node_count()) |position| {
        const view = front.view(@intCast(position)).?;
        const name = name_of(front, view) orelse continue;

        rows[count] = .{
            .category = view.category(),
            .inside_function = is_inside_function(view),
            .name = name,
            .node = view.index(),
            .owner = owner_of(view),
            .parent = view.parent().?.index(),
        };

        count += 1;
    }

    assert(count > 0);

    return rows[0..count];
}

fn name_of(front: *const Front, view: View) ?[]const u8 {
    assert(view.index() < view.node_count());

    const token = switch (view.category()) {
        .declaration => declared_name(view),
        .function => function_name(view),
        .@"struct" => (view.as_container() orelse return null).name_token(),
        else => null,
    } orelse return null;

    return front.tokens()[token].text(front.source);
}

fn function_name(view: View) ?u32 {
    assert(view.category() == .function);

    if ((view.as_function() orelse return null).name_token()) |token| return token;
    if (view != .javascript) return null;

    const string = view.javascript.child_first_of(.string_node) orelse return null;

    return string.token_start();
}

fn declared_name(view: View) ?u32 {
    assert(view.category() == .declaration);

    if (view.as_declaration()) |declaration| return declaration.name_token();
    if (view.as_field()) |field| return field.name_token();

    const is_an_alias = switch (view) {
        .javascript => |held| held.kind() == .type_alias_declaration,
        .python => |held| held.kind() == .type_alias,
        .rust => |held| held.kind() == .item_type,
        .go, .odin, .zig => false,
    };

    if (!is_an_alias) return null;

    const name = view.child_first() orelse return null;

    return name.token_start();
}

fn is_inside_function(view: View) bool {
    assert(view.index() < view.node_count());

    var above = view.parent();

    for (0..view.node_count()) |_| {
        const held = above orelse return false;
        if (held.category() == .function) return true;

        above = held.parent();
    }

    return false;
}

fn owner_of(view: View) u32 {
    assert(view.index() > 0);

    var above = view.parent().?;

    for (0..view.node_count()) |_| {
        const owns = switch (above) {
            .javascript => |held| switch (held.kind()) {
                .ambient_declaration, .export_statement => false,
                else => true,
            },
            .python => switch (above.category()) {
                .file, .function, .lambda, .@"struct" => true,
                else => false,
            },
            .go, .odin, .rust, .zig => true,
        };

        if (owns) return above.index();

        above = above.parent().?;
    }

    unreachable;
}

fn expect_query(
    named: *const NamedNodes,
    front: *const Front,
    rows: []const Named,
    query: *const Query,
) !void {
    assert(query.name.len > 0);
    assert(rows.len <= front.node_count());

    var first: ?u32 = null;
    var found = named.nodes_of(query);

    for (rows) |*row| {
        if (!row.matches(query)) continue;

        const held = found.next() orelse return error.TestNodeMissing;

        try std.testing.expectEqual(row.node, held.index());

        first = first orelse row.node;
    }

    const after = found.next();

    try std.testing.expect(after == null);

    const held: ?u32 = if (named.first(query)) |view| view.index() else null;

    try std.testing.expectEqual(first, held);
}

fn expect_name(
    named: *const NamedNodes,
    front: *const Front,
    rows: []const Named,
    asked: struct { name: []const u8, spelling: NamedNodes.Spelling },
) !void {
    assert(asked.name.len > 0);
    assert(rows.len <= front.node_count());

    const owners = switch (front.language) {
        .javascript, .python, .typescript => true,
        .css, .go, .markup, .odin, .rust, .zig => false,
    };

    for (categories) |category| {
        const query: Query = .{
            .category = category,
            .name = asked.name,
            .spelling = asked.spelling,
        };

        try expect_query(named, front, rows, &query);

        for (0..front.node_count()) |position| {
            try expect_place(named, front, rows, &query, .{ .parent = @intCast(position) });

            if (owners) {
                try expect_place(named, front, rows, &query, .{ .owner = @intCast(position) });
            }
        }

        if (front.language == .python) try expect_place(named, front, rows, &query, .module);
    }
}

fn expect_place(
    named: *const NamedNodes,
    front: *const Front,
    rows: []const Named,
    query: *const Query,
    place: Place,
) !void {
    assert(query.place == .anywhere);
    assert(rows.len <= front.node_count());

    var placed = query.*;

    placed.place = place;

    assert(placed.name.len == query.name.len);

    try expect_query(named, front, rows, &placed);
}

fn expect_case(case: *const Case) !void {
    assert(case.source.len > 0);
    assert(case.source.len <= source_bytes_max);

    var fixture: testing.Fixture = undefined;
    try fixture.init(case.language, case.source);
    defer fixture.deinit();

    const front = fixture.context.front;
    const named = fixture.context.nodes();
    var held: [named_count_max]Named = undefined;
    const rows = collect(front, &held);

    try std.testing.expectEqual(case.named_count, rows.len);

    for (rows) |*row| {
        try expect_name(named, front, rows, .{ .name = row.name, .spelling = .exact });
        try expect_name(named, front, rows, .{ .name = row.name, .spelling = .unquoted });
        try expect_name(named, front, rows, .{ .name = bare(row.name), .spelling = .unquoted });
    }

    try expect_name(named, front, rows, .{ .name = "absent", .spelling = .exact });
    try expect_name(named, front, rows, .{ .name = "'absent'", .spelling = .unquoted });
}

fn chain_written(gpa: std.mem.Allocator, random: std.Random) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    const count = random.intRangeAtMost(u32, 18, 24);
    const nested = random.uintLessThan(u32, count);

    try source.appendSlice(gpa, "class Held:\n    side = 1\n    if side:\n        side = 2\n");

    for (0..count) |index| {
        try source.print(gpa, "    elif side > {d}:\n        width = {d}\n", .{ index, index });

        if (index == nested) {
            try source.appendSlice(gpa, "        def side(self):\n            side = 4\n");
            try source.appendSlice(gpa, "            return lambda: (width := side)\n");
        }

        if (random.boolean()) try source.appendSlice(gpa, "        side = (height := 5)\n");
    }

    try source.appendSlice(gpa, "    width = 6\nheight = 7\n");

    return source.toOwnedSlice(gpa);
}

test "TIGER-1896 the names of a long chain have the owner of a plain climb" {
    const gpa = std.testing.allocator;
    var random_source: std.Random.DefaultPrng = .init(1896);

    for (0..chain_count) |_| {
        const source = try chain_written(gpa, random_source.random());
        defer gpa.free(source);

        var fixture: testing.Fixture = undefined;
        try fixture.init(.python, source);
        defer fixture.deinit();

        const front = fixture.context.front;
        var held: [named_count_max]Named = undefined;
        const rows = collect(front, &held);

        try std.testing.expect(rows.len > 20);

        for ([_][]const u8{ "height", "side", "width" }) |name| {
            try expect_name(fixture.context.nodes(), front, rows, .{
                .name = name,
                .spelling = .exact,
            });
        }
    }
}

test "the nodes of a name are the ones that a scan of the whole file finds" {
    for (&cases) |*case| try expect_case(case);
}

fn collect_prototypes(front: *const Front, rows: *[named_count_max]Named) []const Named {
    assert(front.language == .zig);
    assert(front.node_count() > 0);

    var count: u32 = 0;

    for (0..front.node_count()) |position| {
        const view = front.view(@intCast(position)).?;
        if (view.category() != .parameters) continue;

        const function = view.as_function() orelse continue;
        const token = function.name_token() orelse continue;

        rows[count] = .{
            .category = .parameters,
            .inside_function = false,
            .name = front.tokens()[token].text(front.source),
            .node = view.index(),
            .owner = 0,
            .parent = view.parent().?.index(),
        };

        count += 1;
    }

    assert(count > 0);

    return rows[0..count];
}

test "the prototypes of a zig name are the ones that a scan of the whole file finds" {
    const source =
        \\extern fn height(Side: u32) void;
        \\extern fn height2() void;
        \\const Size = struct {
        \\    extern fn height(Side: u32) void;
        \\    extern "c" fn @"width"(Side: u32) void;
        \\    fn side(Side: *const fn (u32) void) void {}
        \\    fn width() void {}
        \\};
        \\const Shape = struct {
        \\    extern fn height() void;
        \\    const Kept = fn (height: u32) void;
        \\};
        \\
    ;

    var fixture: testing.Fixture = undefined;
    try fixture.init(.zig, source);
    defer fixture.deinit();

    const front = fixture.context.front;
    const named = fixture.context.nodes();
    var held: [named_count_max]Named = undefined;
    const rows = collect_prototypes(front, &held);

    try std.testing.expectEqual(5, rows.len);

    for ([_][]const u8{ "@\"width\"", "height", "height2", "side", "width" }) |name| {
        const query: Query = .{ .category = .parameters, .name = name, .spelling = .exact };

        try expect_query(named, front, rows, &query);

        for (0..front.node_count()) |position| {
            try expect_place(named, front, rows, &query, .{ .parent = @intCast(position) });
        }
    }
}
