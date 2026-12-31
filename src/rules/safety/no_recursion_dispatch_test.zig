const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion = @import("no_recursion.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;
const union_bytes_max: u32 = 1 << 15;

const Case = struct {
    anchors: []const [2]u32,
    language: Language,
    source: []const u8,
};

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    for (cases) |case| {
        assert(case.source.len > 0);

        try testing.expect_anchors(no_recursion, case.language, case.source, case.anchors);
    }
}

test "TIGER-686 a zig element type is found through any nesting of lists, slices, and maps" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.ArrayList([]std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.items[0][1].items[2].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Other = struct {
            \\    fn walk(o: *Other) void {
            \\        _ = o;
            \\    }
            \\};
            \\const Node = struct {
            \\    rows: std.ArrayList([]std.ArrayList(*Other)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.items[0][1].items[2].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.ArrayList([]std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.items[0][1].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 8, 36 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.ArrayList([]std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        for (node.rows.items) |row| for (row) |list| {
            \\            for (list.items) |kid| kid.walk();
            \\        };
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.ArrayList(std.ArrayList([]*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.items[0].items[1][2].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.StringHashMap(std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.get("a").?.walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Other = struct {
            \\    fn walk(o: *Other) void {
            \\        _ = o;
            \\    }
            \\};
            \\const Node = struct {
            \\    rows: std.AutoHashMap(u32, *Other),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.get(1).?.walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.StringHashMap(std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.get("a").?.items[0].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 9, 36 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.AutoHashMap(u32, []std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        var it = node.rows.valueIterator();
            \\        while (it.next()) |row| for (row.*) |list| {
            \\            for (list.items) |kid| kid.walk();
            \\        };
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: [2][]std.ArrayList([]std.ArrayList(*Node)),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows[0][1].items[2][3].items[4].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.SegmentedList(std.ArrayList(*Node), 4),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.at(0).items[1].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Row = std.ArrayList(*Node);
            \\const Node = struct {
            \\    rows: std.ArrayList(Row),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.items[0].items[1].walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 37 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.ArrayList(*Node),
            \\
            \\    fn walk(node: *Node) void {
            \\        for (node.rows.items) |kid| kid.walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 8, 33 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.AutoHashMap(*Node, u32),
            \\
            \\    fn walk(node: *Node) void {
            \\        var it = node.rows.keyIterator();
            \\        while (it.next()) |kid| kid.*.walk();
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Node = struct {
            \\    rows: std.ArrayList(?*Node),
            \\
            \\    fn walk(node: *Node) void {
            \\        node.rows.pop().?.?.walk();
            \\    }
            \\};
            ,
        },
    });
}

test "TIGER-1838 a zig receiver is the argument of a comptime first parameter" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\pub const Mode = enum {
            \\    fast,
            \\    safe,
            \\
            \\    pub fn limit(comptime mode: Mode, n: u32) u32 {
            \\        if (mode == .fast) return Mode.safe.limit(n) * 2;
            \\        return n;
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\pub const Mode = enum {
            \\    fast,
            \\    safe,
            \\
            \\    pub fn limit(comptime mode: Mode, n: u32) u32 {
            \\        if (mode == .fast) return (Mode.safe).limit(n) * 2;
            \\        return n;
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 6, 35 }},
            .language = .zig,
            .source =
            \\pub const Mode = enum {
            \\    fast,
            \\    safe,
            \\
            \\    pub fn limit(comptime mode: Mode, n: u32) u32 {
            \\        if (mode == .fast) return mode.limit(n) * 2;
            \\        return n;
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 7, 27 }},
            .language = .zig,
            .source =
            \\pub const Mode = enum {
            \\    fast,
            \\    safe,
            \\
            \\    pub fn limit(comptime mode: Mode, n: u32) u32 {
            \\        _ = mode;
            \\        if (n > 0) return Mode.safe.limit(n - 1) * 2;
            \\        return n;
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 6, 35 }},
            .language = .zig,
            .source =
            \\pub const Mode = enum {
            \\    fast,
            \\    safe,
            \\
            \\    pub fn limit(mode: Mode, n: u32) u32 {
            \\        if (mode == .fast) return Mode.safe.limit(n) * 2;
            \\        return n;
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{.{ 6, 35 }},
            .language = .zig,
            .source =
            \\pub const Mode = enum {
            \\    fast,
            \\    safe,
            \\
            \\    pub fn limit(mode: Mode, comptime k: u32, n: u32) u32 {
            \\        if (mode == .fast) return Mode.safe.limit(k, n) * 2;
            \\        return n;
            \\    }
            \\};
            ,
        },
    });
}

test "TIGER-1284 a function a method returns directly is what the field holds" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 12, 34 }},
            .language = .typescript,
            .source =
            \\class IgnoreFile {
            \\    private isPathIgnored: (path: string) => boolean;
            \\    private parent: IgnoreFile | undefined;
            \\
            \\    constructor(parent: IgnoreFile) {
            \\        this.parent = parent;
            \\        this.isPathIgnored = this.parse(this.parent);
            \\    }
            \\
            \\    private parse(parent: IgnoreFile | undefined) {
            \\        return (path: string) => {
            \\            if (parent) { return parent.isPathIgnored(path); }
            \\            return false;
            \\        };
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 12, 34 }},
            .language = .typescript,
            .source =
            \\class IgnoreFile {
            \\    private isPathIgnored: (path: string) => boolean;
            \\    private parent: IgnoreFile | undefined;
            \\
            \\    constructor(parent: IgnoreFile) {
            \\        this.parent = parent;
            \\        this.isPathIgnored = this.parse(this.parent);
            \\    }
            \\
            \\    private parse(parent: IgnoreFile | undefined) {
            \\        return function (path: string): boolean {
            \\            if (parent) { return parent.isPathIgnored(path); }
            \\            return false;
            \\        };
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\class IgnoreFile {
            \\    private isPathIgnored: (path: string) => boolean;
            \\    private parent: IgnoreFile | undefined;
            \\
            \\    constructor(parent: IgnoreFile) {
            \\        this.parent = parent;
            \\        this.isPathIgnored = this.parse(this.parent);
            \\    }
            \\
            \\    private parse(parent: IgnoreFile | undefined) {
            \\        return (path: string) => {
            \\            if (parent) { return parent.other(path); }
            \\            return false;
            \\        };
            \\    }
            \\    other(path: string) { return true; }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\class IgnoreFile {
            \\    private isPathIgnored: (path: string) => boolean;
            \\    private parent: IgnoreFile | undefined;
            \\
            \\    constructor(parent: IgnoreFile) {
            \\        this.parent = parent;
            \\        this.isPathIgnored = this.parse(this.parent);
            \\    }
            \\
            \\    private parse(parent: IgnoreFile | undefined) {
            \\        if (parent) parent.isPathIgnored("a");
            \\        return (path: string) => false;
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 11, 44 }},
            .language = .typescript,
            .source =
            \\class IgnoreFile {
            \\    private isPathIgnored: (path: string) => boolean;
            \\    private parent: IgnoreFile | undefined;
            \\
            \\    constructor(parent: IgnoreFile) {
            \\        this.parent = parent;
            \\        this.isPathIgnored = this.parse(this.parent);
            \\    }
            \\
            \\    private parse(parent: IgnoreFile | undefined) {
            \\        return (path: string) => (parent ? parent.isPathIgnored(path) : false);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\class IgnoreFile {
            \\    private isPathIgnored: (path: string) => boolean;
            \\    private parent: IgnoreFile | undefined;
            \\
            \\    constructor(parent: IgnoreFile) {
            \\        this.parent = parent;
            \\        this.isPathIgnored = this.parse(this.parent);
            \\    }
            \\
            \\    private parse(parent: IgnoreFile | undefined) {
            \\        return (path: string) => false;
            \\    }
            \\    check(p: IgnoreFile) { return p.isPathIgnored("a"); }
            \\}
            ,
        },
    });
}

test "an annotated callback parameter keeps its type when the collection has none" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 3, 44 }},
            .language = .typescript,
            .source =
            \\class W {
            \\    m(): boolean {
            \\        return this.kids.some((item: W) => item.m());
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 44 }},
            .language = .typescript,
            .source =
            \\class W<T = any> {
            \\    m(): boolean {
            \\        return this.kids.some((item: W) => item.m());
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 61 }},
            .language = .typescript,
            .source =
            \\class W {
            \\    m(): boolean {
            \\        return [...this.kids.values()].forEach((item: W) => item.m());
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 57 }},
            .language = .typescript,
            .source =
            \\class W {
            \\    m(): boolean {
            \\        return this.intro((c, r) => c.some((item: W) => item.m()));
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 40 }},
            .language = .typescript,
            .source =
            \\class W {
            \\    m(): boolean {
            \\        return this.intro((item: W) => item.m());
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 55 }},
            .language = .typescript,
            .source =
            \\class W {
            \\    m(): boolean {
            \\        return this.intro(function (item: W) { return item.m(); });
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 3, 9 }, .{ 2, 5 } },
            .language = .typescript,
            .source =
            \\class W {
            \\    m(): boolean {
            \\        const f = (item: W) => item.m();
            \\        return f(this.a);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 1, 1 }, .{ 5, 5 } },
            .language = .typescript,
            .source =
            \\function m(item: W) {
            \\    return [1].some((other: W) => other.m());
            \\}
            \\class W {
            \\    m() {
            \\        return m(this);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 34 }},
            .language = .typescript,
            .source =
            \\interface A {}
            \\abstract class B {
            \\    abstract m(): void;
            \\}
            \\class W extends B implements A {
            \\    m(): void {
            \\        this.k.forEach((f: W) => f.m());
            \\    }
            \\}
            \\class V extends W {
            \\    m(): void {
            \\        super.m();
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\class V {
            \\    m(): boolean {
            \\        return true;
            \\    }
            \\}
            \\
            \\class W {
            \\    kids: W[];
            \\
            \\    m(): boolean {
            \\        return this.kids.some((item: V) => item.m());
            \\    }
            \\}
            ,
        },
    });
}

fn union_source_write(
    writer: *std.Io.Writer,
    options: *const struct { first: []const u8, rest: []const u8, width: u32 },
) !void {
    assert(options.width > 1);
    assert(options.first.len > 0);

    try writer.print("class E0 {s}\n", .{options.first});

    for (1..options.width) |index| try writer.print("class E{d} {s}\n", .{ index, options.rest });

    try writer.writeAll("type Expr = E0");

    for (1..options.width) |index| try writer.print(" | E{d}", .{index});

    try writer.writeAll(";\n");
}

test "TIGER-1678 a union of more than 32 classes binds however the receiver takes its type" {
    const cases = [_]struct { column: u32, first: []const u8, rest: []const u8 }{
        .{
            .column = 45,
            .first = "{ cmp(o: unknown): number { return (o as Expr).cmp(this); } }",
            .rest = "{ cmp(o: unknown): number { return 0; } }",
        },
        .{
            .column = 56,
            .first = "{ cmp(o: Expr[]): number { for (const p of o) p.cmp(o); return 0; } }",
            .rest = "{ cmp(o: unknown): number { return 0; } }",
        },
        .{
            .column = 44,
            .first = "{ cmp(o: Expr[]): number { return o[0].cmp(o); } }",
            .rest = "{ cmp(o: unknown): number { return 0; } }",
        },
        .{
            .column = 55,
            .first = "{ cmp(o: Expr): number { const p = o; return p.cmp(this); } }",
            .rest = "{ cmp(o: unknown): number { return 0; } }",
        },
        .{
            .column = 66,
            .first = "{ constructor(private n: Expr) {} cmp(o: Expr) { return this.n.cmp(o); } }",
            .rest = "{ cmp(o: unknown): number { return 0; } }",
        },
        .{
            .column = 39,
            .first = "{ get cmp(): number { return this.next.cmp; } next: Expr = new E1(); }",
            .rest = "{ get cmp(): number { return 0; } }",
        },
    };

    var buffer: [union_bytes_max]u8 = undefined;

    for (cases) |case| {
        for ([_]u32{ 32, 33, 40 }) |width| {
            var writer: std.Io.Writer = .fixed(&buffer);

            try union_source_write(&writer, &.{
                .first = case.first,
                .rest = case.rest,
                .width = width,
            });

            const anchors = [_][2]u32{.{ 1, case.column }};

            try testing.expect_anchors(no_recursion, .typescript, writer.buffered(), &anchors);
        }
    }
}
