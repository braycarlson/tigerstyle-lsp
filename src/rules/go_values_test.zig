const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_types = @import("go_types.zig");
const go_values = @import("go_values.zig");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const GoView = scylla.go.View;
const Case = struct { []const u8, []const u8 };
const pointer_marks = "****";

const declarations =
    \\package p
    \\
    \\import (
    \\    "net/http"
    \\    w "time"
    \\)
    \\
    \\type Count int
    \\type Items []Pair
    \\type Named = Pair
    \\type Next func(yield func(string, Pair) bool)
    \\type Pointer *Pair
    \\
    \\type Base struct {
    \\    level Count
    \\    *Deep
    \\}
    \\
    \\type Deep struct {
    \\    http.Client
    \\    depth, width int
    \\}
    \\
    \\type Pair struct {
    \\    Base
    \\    header http.Header
    \\    items  Items
    \\    next   *Pair
    \\    rows   [3]Base
    \\}
    \\
    \\type Reader interface {
    \\    Read(into []byte) (count int, err error)
    \\    Writer
    \\}
    \\
    \\type Writer interface{ Write(from []byte) (int, error) }
    \\
    \\const large, small = 1.5, 1
    \\
    \\var state = Pair{}
    \\var first, second = split()
    \\
    \\func (b *Base) up(by Count) Base  { return *b }
    \\func (p Pair) split() (left, right Pair, ok bool) { return p, p, true }
    \\func generic[T any](held T) T     { return held }
    \\func split() (Pair, *Base)        { return state, nil }
    \\
    \\func run(p *Pair, items Items, rest ...string) (named map[string]Pair) {
    \\    base := p.up(3)
    \\    left, right, ok := p.split()
    \\    found, held := named["a"]
    \\    var reader Reader = nil
    \\    var typed, other Count
    \\    stream := make(chan Base, small)
    \\    got, open := <-stream
    \\    anything := any(p)
    \\    cast, fits := anything.(*Deep)
    \\    each := func(count int) (Items, error) { return nil, nil }
    \\    table := [...]Pair{{}, {}}
    \\    scaled := 2 * large
    \\    counted := small * typed
    \\    moved := small << typed
    \\    var iterate Next
    \\    for index, item := range items { sink(index, item) }
    \\    for name, item := range iterate { sink(name, item) }
    \\    for step := range typed { sink(step) }
    \\    for place, letter := range rest[0] { sink(place, letter) }
    \\    switch kind := anything.(type) {
    \\    case Items:
    \\        sink(kind)
    \\    case Pair, Base:
    \\        sink(kind)
    \\    }
    \\    {
    \\        type Pair map[string]int
    \\        inner := Pair{}
    \\        sink(inner, Named{})
    \\    }
    \\
;

fn expect_kinds(source: []const u8, cases: []const Case) !void {
    assert(source.len > 0);
    assert(cases.len > 0);

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const context = &fixture.context;

    try std.testing.expect(!context.front.has_diagnostics());

    var checked: u32 = 0;

    for (0..context.front.node_count()) |index| {
        const call = context.view(@intCast(index)).go.as_call() orelse continue;
        const callee = call.callee().?;
        if (!std.mem.eql(u8, callee.text(source), "sink")) continue;

        var arguments = call.arguments();

        for (0..arguments.remaining) |_| {
            const argument = arguments.next() orelse break;
            const case = &cases[checked];
            var buffer: [64]u8 = undefined;

            errdefer std.debug.print("{s}\n", .{argument.text(source)});

            try std.testing.expectEqualStrings(case[0], argument.text(source));
            try std.testing.expectEqualStrings(case[1], try kind_of(&buffer, context, argument));

            checked += 1;
        }
    }

    try std.testing.expectEqual(cases.len, checked);
}

fn kind_of(buffer: []u8, context: *const Context, expression: GoView) ![]const u8 {
    assert(buffer.len > pointer_marks.len);
    assert(expression.index() < context.front.node_count());

    const held = go_values.type_of(context, expression) orelse return "unknown";
    const plain = go_types.underlying(context, &held) orelse return "unknown";
    const marks = pointer_marks[0..plain.pointer_count];

    return switch (plain.head) {
        .declared => |view| std.mem.print(
            buffer,
            "{s}{s}",
            .{ marks, view.child_first().?.text(context.source) },
        ),
        .elements => std.mem.print(buffer, "{s}slice", .{marks}),
        .imported => |imported| std.mem.print(
            buffer,
            "{s}{s}.{s}",
            .{ marks, imported.path, imported.name },
        ),
        .parameter => "parameter",
        .predeclared => |name| std.mem.print(buffer, "{s}{s}", .{ marks, name }),
        .shape => |shape| std.mem.print(buffer, "{s}{s}", .{ marks, name_of(shape) }),
        .standard => "standard",
        .unresolved => "unresolved",
    };
}

fn name_of(shape: GoView) []const u8 {
    assert(shape.index() > 0);

    const name = switch (shape.kind()) {
        .array_type => if (go_types.array_length(shape) == null) "slice" else "array",
        .chan_type => "chan",
        .func_type => "func",
        .interface_type => "interface",
        .map_type => "map",
        .struct_type => "struct",
        else => unreachable,
    };

    assert(name.len > 0);

    return name;
}

test "TIGER-1516 a go expression has the type its declarations give it" {
    const statements = [_]Case{
        .{ "index", "int" },
        .{ "item", "struct" },
        .{ "name", "string" },
        .{ "item", "struct" },
        .{ "step", "int" },
        .{ "place", "int" },
        .{ "letter", "rune" },
        .{ "kind", "slice" },
        .{ "kind", "any" },
        .{ "inner", "map" },
        .{ "Named{}", "struct" },
    };

    const expressions = [_]Case{
        .{ "&p.rows", "*array" },
        .{ "(*Pair)(nil)", "*Pair" },
        .{ "(*p)", "struct" },
        .{ "-typed", "int" },
        .{ "Count(1)", "int" },
        .{ "Reader.Read", "unknown" },
        .{ "[]Pair{}[0].items[1:]", "slice" },
        .{ "append(items, state)", "slice" },
        .{ "base", "struct" },
        .{ "cast", "*Deep" },
        .{ "counted", "int" },
        .{ "each(1)", "slice" },
        .{ "first", "struct" },
        .{ "fits", "bool" },
        .{ "found", "struct" },
        .{ "generic[Pair](state)", "parameter" },
        .{ "generic[Pair]", "func" },
        .{ "got.level", "int" },
        .{ "held", "bool" },
        .{ "http.DefaultClient", "unknown" },
        .{ "items[0].header", "net/http.Header" },
        .{ "left", "struct" },
        .{ "len(items)", "int" },
        .{ "max(1, typed)", "int" },
        .{ "missing", "unknown" },
        .{ "moved", "int" },
        .{ "new(Pair).next", "*Pair" },
        .{ "new(state)", "*Pair" },
        .{ "ok", "bool" },
        .{ "open", "bool" },
        .{ "other", "int" },
        .{ "p.Client", "net/http.Client" },
        .{ "p.Do", "unknown" },
        .{ "p.depth", "int" },
        .{ "p.next.rows[0].up", "func" },
        .{ "p.next.rows[0].up(1).width", "int" },
        .{ "reader.Read(nil)", "int" },
        .{ "reader.Write", "func" },
        .{ "rest", "slice" },
        .{ "rest[0][0]", "byte" },
        .{ "right.level", "int" },
        .{ "scaled", "float64" },
        .{ "second", "*Base" },
        .{ "stream", "chan" },
        .{ "string(rest[0][1:])", "string" },
        .{ "table", "array" },
        .{ "table[:]", "slice" },
        .{ "typed == other", "bool" },
        .{ "w.Duration(5)", "time.Duration" },
        .{ "w.Now().UTC().Sub(w.Time{})", "time.Duration" },
        .{ "w.Second", "time.Duration" },
        .{ "2 * w.Second", "time.Duration" },
        .{ "w.Tick(1)", "unknown" },
    };

    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, declarations);

    for (&expressions) |*case| try source.print(gpa, "    sink({s})\n", .{case[0]});

    try source.appendSlice(gpa, "    return named\n}\n");
    try expect_kinds(source.items, &(statements ++ expressions));
}

test "TIGER-1516 a go name spells a type only where it is bound to one" {
    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, "package p\n\ntype count int\n\nvar held, other = 1, count(held)\n");
    defer fixture.deinit();

    const context = &fixture.context;
    const call = context.view(context.front.nodes_of(.call)[0]).go.as_call().?;
    const callee = go_types.spelled(context, call.callee().?).?;
    var arguments = call.arguments();
    const argument = arguments.next().?;

    try std.testing.expect(callee.head == .declared);
    try std.testing.expect(go_types.spelled(context, argument) == null);
}

test "TIGER-1516 a go value behind more pointers than a type can spell has no type" {
    const gpa = std.testing.allocator;
    const depths = [_]u32{ 1, 63, 64, 65, 200 };

    for (depths) |depth| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);

        try source.appendSlice(gpa, "package p\n\nfunc run() {\n    var held int\n    sink(");

        for (0..depth) |_| try source.appendSlice(gpa, "& ");

        try source.appendSlice(gpa, "held)\n}\n");

        var fixture: testing.Fixture = undefined;
        try fixture.init(.go, source.items);
        defer fixture.deinit();

        const context = &fixture.context;
        const call = context.view(context.front.nodes_of(.call)[0]).go.as_call().?;
        var arguments = call.arguments();
        const held = go_values.type_of(context, arguments.next().?);
        const count: u32 = if (held) |known| known.pointer_count else 0;

        try std.testing.expectEqual(if (depth > 64) 0 else depth, count);
    }
}
