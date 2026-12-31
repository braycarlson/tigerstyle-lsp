const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;

const Case = struct {
    anchors: []const [2]u32,
    language: Language,
    source: []const u8,
};

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    for (cases) |case| {
        assert(case.source.len > 0);

        errdefer std.debug.print("{s}\n", .{case.source});

        try testing.expect_anchors(no_dynamic_alloc, case.language, case.source, case.anchors);
    }
}

test "a create that stands where an error union cannot stays quiet" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(bus: *Bus, payload: u32) !void {
            \\    bus.emit(&Event.create(payload, @as(u64, 0)));
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(bus: *Bus, payload: u32, ticks: u128) !void {
            \\    bus.emit(&Event.create(payload, @min(ticks, 4)));
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(bus: *Bus, payload: u32, ticks: u128) !void {
            \\    bus.emit(&Event.create(payload, ticks + 1));
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(bus: *Bus, payload: u32) !void {
            \\    bus.emit(&Event.create(payload, @sizeOf(Event)));
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(bus: *Bus, payload: u32, ticks: u128) !void {
            \\    bus.emit(&Event.create(payload, @truncate(ticks)));
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 14 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(gpa: std.mem.Allocator, bus: *Bus, event: Event) !void {
            \\    bus.emit(gpa.create(@TypeOf(event)) catch return);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 15 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(gpa: std.mem.Allocator, bus: *Bus) !void {
            \\    bus.emit(&gpa.create(@import("node.zig")));
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 15 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Event = @import("event.zig").Event;
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(gpa: std.mem.Allocator, bus: *Bus, event: Event) !void {
            \\    bus.emit(&gpa.create(@TypeOf(event)));
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 15 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Bus = @import("bus.zig").Bus;
            \\
            \\pub fn run(gpa: std.mem.Allocator, bus: *Bus) !void {
            \\    bus.emit(&gpa.create(@Vector(4, u8)));
            \\}
            ,
        },
    });
}

test "a growth call whose value is dropped in any statement position stays quiet" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .one => {
            \\            list.append(1);
            \\        },
            \\        else => {},
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const run2 = @import("two.zig").run2;
            \\
            \\pub fn run(list: *List) !void {
            \\    run2() catch list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const run2 = @import("two.zig").run2;
            \\
            \\pub fn run(list: *List) !void {
            \\    run2() catch |err| switch (err) {
            \\        error.Full => list.append(1),
            \\        else => list.append(2),
            \\    };
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, ready: bool) !void {
            \\    while (ready) : (list.append(1)) {}
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    defer list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .one => {},
            \\        else => |v| list.append(v),
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    errdefer list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, items: []const u32) !void {
            \\    for (items) |_| {} else list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    (list.append(1));
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, map: *std.AutoHashMapUnmanaged(u32, u32)) !void {
            \\    if (map.get(1)) |v| list.append(v) else list.append(2);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .one => {},
            \\        inline else => |v, tag| list.appendSlice(v, tag),
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    blk: {
            \\        list.append(1);
            \\        break :blk;
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .three => {},
            \\        .one, .two => |v| list.append(v),
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    nosuspend list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, map: *std.AutoHashMapUnmanaged(u32, u32)) !void {
            \\    map.get(1) orelse list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .one => |v| list.append(v),
            \\        .two => |v| list.append(v),
            \\        .three => {},
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind, ready: bool) !void {
            \\    if (ready) switch (kind) {
            \\        .one => |v| list.append(v),
            \\        else => |v| list.append(v),
            \\    };
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, ready: bool) !void {
            \\    while (ready) {} else list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 20 }},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    const held = blk: {
            \\        break :blk list.append(1);
            \\    };
            \\    try held;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 21 }},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .one => {},
            \\        else => |v| list.append(v) catch return,
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 9 }},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    if (list.append(1)) |_| {} else |err| return err;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    return list.append(1);
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 6, 21 }, .{ 7, 21 } },
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    return switch (kind) {
            \\        .one => |v| list.append(v),
            \\        .two => |v| list.append(v),
            \\        .three => {},
            \\    };
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 13 }},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List) !void {
            \\    switch (list.append(1) catch return) {
            \\        else => {},
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 6, 25 }, .{ 7, 25 } },
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    switch (kind) {
            \\        .one => |v| try list.append(v),
            \\        .two => |v| try list.append(v),
            \\        .three => {},
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 31 }},
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const run2 = @import("two.zig").run2;
            \\
            \\pub fn run(list: *List) !void {
            \\    const held = run2() catch list.append(1);
            \\    try held;
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 4, 29 }, .{ 4, 49 } },
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, ready: bool) !void {
            \\    const held = if (ready) list.append(1) else list.append(2);
            \\    held catch return;
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 6, 21 }, .{ 7, 21 } },
            .language = .zig,
            .source =
            \\const List = @import("list.zig").List;
            \\const Kind = union(enum) { one: u32, two: u32, three: void };
            \\
            \\pub fn run(list: *List, kind: Kind) !void {
            \\    const held = switch (kind) {
            \\        .one => |v| list.append(v),
            \\        .two => |v| list.append(v),
            \\        .three => return,
            \\    };
            \\    try held;
            \\}
            ,
        },
    });
}

test "a growth call reports only with an argument count the standard method takes" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.getOrPutAdapted(1, 2, 3, 4);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.appendNTimes(1, 2, 3, 4);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.clone(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.dupe(1, 2, 3);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.ensureTotalCapacity(8, 8, 4);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.getOrPut(1, 2, 3);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.insertSlice(1, 2, "text", .before);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.addManyAt(1, 2, 3, 4);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.toOwnedSlice(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.put(1, 2, 3, 4, "text", .replace);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.replaceRange(0, 4, "text", .undoable, true);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.resize(640, 480, 1, .fifo);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(grid: *Grid) !void {
            \\    try grid.walk(grid.root, grid.visitor);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.getOrPutAdapted(gpa, 1, .{});
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.getOrPutContextAdapted(gpa, 1, .{}, .{});
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.appendNTimes(gpa, 0, 4);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.resize(gpa, 8, true);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\pub fn run(gpa: std.mem.Allocator) !void {
            \\    _ = try gpa.dupe(u8, "text");
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.ensureTotalCapacity(gpa, 8);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.insertSlice(gpa, 0, "text");
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.put(gpa, 1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.putContext(gpa, 1, 2, .{});
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.replaceRange(gpa, 0, 1, "text");
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\pub fn run(gpa: std.mem.Allocator) !void {
            \\    _ = try gpa.allocSentinel(u8, 4, 0);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\const Grid = @import("grid.zig").Grid;
            \\
            \\pub fn run(gpa: std.mem.Allocator, grid: *Grid) !void {
            \\    _ = try grid.walk(gpa);
            \\}
            ,
        },
    });
}

test "a call on a queue or with an io handle in front never allocates" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, items: []const u32) !void {
            \\    _ = try pool.aliased.put(pool.alt, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(inner: Inner, items: []const u32) !void {
            \\    _ = try inner.jobs.put(inner.runtime, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, items: []const u32) !void {
            \\    _ = try pool.jobs.put(pool.runtime, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Host = @This();
            \\jobs: std.Io.Queue(u32),
            \\runtime: std.Io,
            \\
            \\pub fn one(self: *Host, items: []const u32) !void {
            \\    _ = try self.jobs.put(self.runtime, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\const Event = @import("event.zig").Event;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool) !void {
            \\    _ = try Event.create(pool.runtime, "path");
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, items: []const u32) !void {
            \\    const jobs = &pool.jobs;
            \\    const how = pool.runtime;
            \\    _ = try jobs.put(how, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool) !void {
            \\    _ = try pool.map.put(pool.runtime, 1, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, items: []const u32) !void {
            \\    _ = try pool.optional.?.put(pool.alt, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, items: []const u32) !void {
            \\    _ = try pool.held.jobs.put(pool.held.runtime, items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\const Runner = struct {
            \\    const Host = @This();
            \\    jobs: Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\
            \\    pub fn one(self: *Host, items: []const u32) !void {
            \\        _ = try self.jobs.put(self.runtime, items, 1);
            \\    }
            \\
            \\    pub fn two(self: *@This(), items: []const u32) !void {
            \\        _ = try self.jobs.put(self.runtime, items, 1);
            \\    }
            \\};
            \\
            \\pub fn run(self: u32) !void {
            \\    _ = self;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, items: []const u32) !void {
            \\    _ = try pool.jobs.put(pool.threaded.io(), items, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 31, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\const Other = struct { jobs: std.AutoHashMapUnmanaged(u32, u32), runtime: u32 };
            \\
            \\pub fn run(other: *Other, payload: u32) !void {
            \\    const jobs = &other.jobs;
            \\    const how = other.runtime;
            \\    _ = try jobs.put(how, payload, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 28, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, payload: u32) !void {
            \\    _ = try pool.map.put(pool.gpa, payload, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 29, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\const Other = struct { jobs: std.AutoHashMapUnmanaged(u32, u32), runtime: u32 };
            \\
            \\pub fn run(other: *Other, payload: u32) !void {
            \\    _ = try other.jobs.put(other.runtime, payload, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 33, 17 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\const Runner = struct {
            \\    const Host = @This();
            \\    jobs: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: u32,
            \\
            \\    pub fn one(self: *Host, item: u32) !void {
            \\        _ = try self.jobs.put(self.runtime, item);
            \\    }
            \\};
            \\
            \\pub fn run(self: u32) !void {
            \\    _ = self;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 28, 13 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Io = std.Io;
            \\const Queue = std.Io.Queue;
            \\
            \\const Pool = struct {
            \\    gpa: std.mem.Allocator,
            \\    jobs: std.Io.Queue(u32),
            \\    aliased: Queue(u32),
            \\    short: *Io.Queue(u32),
            \\    optional: ?*Io.Queue(u32),
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    runtime: std.Io,
            \\    alt: Io,
            \\    threaded: *std.Io.Threaded,
            \\    inner: Inner,
            \\    held: *Inner,
            \\};
            \\const Inner = struct {
            \\    jobs: std.Io.Queue(u32),
            \\    runtime: Io,
            \\    map: std.AutoHashMapUnmanaged(u32, u32),
            \\    deep: struct {
            \\        jobs: Queue(u32),
            \\    },
            \\};
            \\
            \\pub fn run(pool: *Pool, payload: u32) !void {
            \\    _ = try pool.missing.put(payload, 1);
            \\}
            ,
        },
    });
}

test "a call that draws from a fixed buffer stays quiet" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const format = std.fmt;
            \\
            \\pub fn run(payload: u32, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try format.allocPrint(fixed.allocator(), "{d}", .{payload});
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\pub fn run(buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try scratch.dupe(u8, buffer);
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const List = @import("list.zig").List;
            \\
            \\pub fn run(list: *List, payload: u32, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    try list.append(scratch, payload);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Parser = @import("parser.zig").Parser;
            \\
            \\pub fn run(buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try Parser.parse(scratch, buffer);
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const format = std.fmt;
            \\
            \\pub fn run(payload: u32, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try format.allocPrint(scratch, "{d}", .{payload});
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Parser = @import("parser.zig").Parser;
            \\
            \\pub fn run(buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try Parser.parse(&fixed, buffer);
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 19 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Parser = @import("parser.zig").Parser;
            \\
            \\pub fn run(gpa: std.mem.Allocator, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    var arena = std.heap.ArenaAllocator.init(gpa);
            \\    const t = try Parser.parse(arena.allocator(), scratch, buffer);
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\pub fn run(gpa: std.mem.Allocator, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    var lists: std.ArrayList(std.heap.FixedBufferAllocator) = .empty;
            \\    try lists.append(gpa, fixed);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 19 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Parser = @import("parser.zig").Parser;
            \\
            \\pub fn run(gpa: std.mem.Allocator, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try Parser.parse(gpa, buffer);
            \\    _ = t;
            \\    _ = scratch;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 9 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\
            \\pub fn run(
            \\    gpa: std.mem.Allocator,
            \\    lists: *std.ArrayList(std.heap.FixedBufferAllocator),
            \\    fixed: std.heap.FixedBufferAllocator,
            \\) !void {
            \\    try lists.append(gpa, fixed);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 19 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Parser = @import("parser.zig").Parser;
            \\
            \\pub fn run(gpa: std.mem.Allocator, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try Parser.parse(scratch, gpa, buffer);
            \\    _ = t;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 19 }},
            .language = .zig,
            .source =
            \\const std = @import("std");
            \\const Parser = @import("parser.zig").Parser;
            \\
            \\pub fn run(gpa: std.mem.Allocator, buffer: []u8) !void {
            \\    var fixed = std.heap.FixedBufferAllocator.init(buffer);
            \\    const scratch = fixed.allocator();
            \\    const t = try Parser.parse(gpa, scratch, buffer);
            \\    _ = t;
            \\}
            ,
        },
    });
}
