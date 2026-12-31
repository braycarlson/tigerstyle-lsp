const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const testing = @import("../testing.zig");
const Allocator = std.mem.Allocator;
const Language = scylla.Language;

const Argument = enum {
    first,
    fresh,
    second,
};

const Call = struct {
    first: Argument,
    second: Argument,
    target: u32,
};

const Caller = struct {
    call_count: u32,
    calls: [call_count_max]Call,
    write: Write,

    fn of(targets: []const u32, write: Write) Caller {
        assert(targets.len <= call_count_max);
        assert(std.enums.tagName(Write, write) != null);

        var caller: Caller = .{
            .call_count = @intCast(targets.len),
            .calls = undefined,
            .write = write,
        };

        for (targets, caller.calls[0..targets.len]) |target, *call| {
            call.* = .{ .first = .first, .second = .second, .target = target };
        }

        return caller;
    }

    fn random(generator: std.Random, caller_count: u32) Caller {
        assert(caller_count > 0);
        assert(caller_count <= caller_count_max);

        var caller: Caller = .{
            .call_count = generator.uintLessThan(u32, call_count_max + 1),
            .calls = undefined,
            .write = if (generator.uintLessThan(u32, 4) == 0) generator.enumValue(Write) else .none,
        };

        for (caller.calls[0..caller.call_count]) |*call| {
            call.* = .{
                .first = generator.enumValue(Argument),
                .second = generator.enumValue(Argument),
                .target = generator.uintLessThan(u32, caller_count),
            };
        }

        return caller;
    }
};

const Closure = struct {
    reached: [place_count_max]Places,
    written: Places,

    fn changes(closure: *const Closure, caller: u32, place: Place) bool {
        assert(caller < caller_count_max);

        const position = position_of(caller, place);

        assert(position < place_count_max);

        if (closure.written.isSet(position)) return true;
        return closure.reached[position].intersectWith(closure.written).count() > 0;
    }

    fn link(closure: *Closure, caller: u32, call: *const Call) void {
        assert(caller < caller_count_max);
        assert(call.target < caller_count_max);

        const outside = position_of(caller, .outside);

        closure.reached[outside].set(position_of(call.target, .outside));

        if (place_lent(call.first)) |place| {
            closure.reached[position_of(caller, place)].set(position_of(call.target, .first));
        }

        if (place_lent(call.second)) |place| {
            closure.reached[position_of(caller, place)].set(position_of(call.target, .second));
        }
    }

    fn of(callers: []const Caller) Closure {
        assert(callers.len > 0);
        assert(callers.len <= caller_count_max);

        var closure: Closure = .{
            .reached = @splat(.empty),
            .written = .empty,
        };

        for (callers, 0..) |*caller, index| {
            const row: u32 = @intCast(index);

            if (place_written(caller.write)) |place| closure.written.set(position_of(row, place));
            for (caller.calls[0..caller.call_count]) |*call| closure.link(row, call);
        }

        for (0..place_count_max) |through| {
            for (&closure.reached) |*row| {
                if (row.isSet(through)) row.setUnion(closure.reached[through]);
            }
        }

        return closure;
    }
};

const Linked = struct {
    head: []const u8,
    language: Language,
    link: []const u8,
    path: []const u8,
    tail: []const u8,
    write: []const u8,
};

const Looped = struct {
    head: []const u8,
    language: Language,
    path: []const u8,
    round: []const u8,
    tail: []const u8,
};

const Place = enum { first, outside, second };

const Returned = union(enum) {
    first,
    fresh,
    outside,
    result: Call,
    second,

    fn random(generator: std.Random, returner_count: u32) Returned {
        assert(returner_count > 0);
        assert(returner_count <= returner_count_max);

        return switch (generator.uintLessThan(u32, 8)) {
            0 => .first,
            1 => .second,
            2, 3 => .fresh,
            4 => .outside,
            else => .{ .result = .{
                .first = generator.enumValue(Argument),
                .second = generator.enumValue(Argument),
                .target = generator.uintLessThan(u32, returner_count),
            } },
        };
    }
};

const Returner = struct {
    otherwise: Returned,
    returned: Returned,

    fn places(returner: *const Returner, known: []const ReturnedPlaces) ReturnedPlaces {
        assert(known.len > 0);
        assert(known.len <= returner_count_max);

        var held: ReturnedPlaces = .empty;

        for ([_]Returned{ returner.returned, returner.otherwise }) |returned| {
            switch (returned) {
                .first => held.insert(.first),
                .fresh => {},
                .outside => held.insert(.outside),
                .result => |call| held.setUnion(places_through(&call, known[call.target])),
                .second => held.insert(.second),
            }
        }

        return held;
    }

    fn places_through(call: *const Call, called: ReturnedPlaces) ReturnedPlaces {
        assert(call.target < returner_count_max);
        assert(called.count() <= std.enums.values(Place).len);

        var held: ReturnedPlaces = .empty;

        if (called.contains(.outside)) held.insert(.outside);

        if (called.contains(.first)) {
            if (place_lent(call.first)) |place| held.insert(place);
        }

        if (called.contains(.second)) {
            if (place_lent(call.second)) |place| held.insert(place);
        }

        return held;
    }
};

const ReturnerSources = struct {
    language: Language,
    returners: []const Returner,

    fn reports(sources: *const ReturnerSources, returner: u32, place: Place) bool {
        assert(place != .outside);
        assert(returner < sources.returners.len);

        var known: [returner_count_max]ReturnedPlaces = @splat(.empty);
        const held = known[0..sources.returners.len];

        for (0..sources.returners.len * std.enums.values(Place).len) |_| {
            for (sources.returners, held) |*row, *places| places.setUnion(row.places(held));
        }

        return held[returner].contains(.outside) or held[returner].contains(place);
    }

    fn write_returned(
        sources: *const ReturnerSources,
        gpa: Allocator,
        source: *std.ArrayList(u8),
        returned: *const Returned,
    ) !void {
        const syntax: Syntax = .of(sources.language);

        assert(source.items.len > 0);
        assert(sources.returners.len > 0);

        switch (returned.*) {
            .first => try source.appendSlice(gpa, "return a"),
            .fresh => try source.appendSlice(gpa, "return [1]"),
            .outside => try source.appendSlice(gpa, "return items"),
            .result => |call| try source.print(gpa, "return f{d}({s}, {s})", .{
                call.target,
                syntax.arguments.get(call.first),
                syntax.arguments.get(call.second),
            }),
            .second => try source.appendSlice(gpa, "return b"),
        }

        try source.print(gpa, "{s}\n", .{syntax.stop});
    }

    fn written(sources: *const ReturnerSources, gpa: Allocator) ![]u8 {
        const is_python = sources.language == .python;
        const syntax: Syntax = .of(sources.language);

        assert(sources.returners.len > 0);
        assert(sources.returners.len <= returner_count_max);

        var source: std.ArrayList(u8) = .empty;
        errdefer source.deinit(gpa);

        try source.appendSlice(gpa, if (is_python) "items = []\n\n\n" else "const items = [];\n\n");

        for (sources.returners, 0..) |*returner, index| {
            try source.print(gpa, "{s}f{d}{s}", .{ syntax.keyword, index, syntax.open });
            try source.appendSlice(gpa, if (is_python) "    if a:\n        " else "    if (a) ");
            try sources.write_returned(gpa, &source, &returner.returned);
            try source.appendSlice(gpa, "    ");
            try sources.write_returned(gpa, &source, &returner.otherwise);
            try source.appendSlice(gpa, if (is_python) "\n\n" else "}\n\n");
        }

        for (0..sources.returners.len) |index| {
            for ([_][]const u8{ "a, [1]", "[1], b" }, 0..) |lent, position| {
                try source.print(gpa, "{s}w{d}_{d}{s}    f{d}({s}).{s}(1){s}\n{s}", .{
                    syntax.keyword,
                    index,
                    position,
                    syntax.open,
                    index,
                    lent,
                    if (is_python) "append" else "push",
                    syntax.stop,
                    syntax.close,
                });
            }
        }

        try source.appendSlice(gpa, syntax.check);

        for (0..sources.returners.len) |index| {
            for (0..2) |position| try source.print(gpa, "{s}w{d}_{d}(a, b){s}\n", .{
                syntax.site[0],
                index,
                position,
                syntax.site[1],
            });
        }

        try source.appendSlice(gpa, syntax.tail);

        return source.toOwnedSlice(gpa);
    }
};

const Shape = enum {
    chain,
    hub,
    ring,
    star,

    fn callers(shape: Shape, gpa: Allocator, count: u32) ![]Caller {
        assert(count > 1);
        assert(count <= std.math.maxInt(u16));

        const held = try gpa.alloc(Caller, if (shape == .hub) 1 else count);
        const last = held.len - 1;

        for (held, 0..) |*caller, index| {
            const after: u32 = @intCast(index + 1);

            caller.* = switch (shape) {
                .chain => if (index == last) .of(&.{}, .first) else .of(&.{after}, .none),
                .hub => .of(&.{}, .second),
                .ring => if (index == last) .of(&.{0}, .outside) else .of(&.{after}, .none),
                .star => if (index == 0) .of(&.{}, .outside) else .of(&.{0}, .none),
            };
        }

        assert(held.len > 0);

        return held;
    }
};

const Site = struct {
    lent: [2]Argument,
    target: u32,
};

const Sources = struct {
    callers: []const Caller,
    language: Language,
    site_count: u32,

    fn reports(sources: *const Sources, closure: *const Closure, site: Site) bool {
        assert(site.target < sources.callers.len);
        assert(sources.callers.len <= caller_count_max);

        const lent = site.lent;

        if (closure.changes(site.target, .outside)) return true;

        if (place_lent(lent[0]) != null) {
            if (closure.changes(site.target, .first)) return true;
        }

        if (place_lent(lent[1]) == null) return false;

        return closure.changes(site.target, .second);
    }

    fn site_at(sources: *const Sources, position: u32) Site {
        const caller_count: u32 = @intCast(sources.callers.len);
        const lent = Syntax.of(sources.language).lent;

        assert(caller_count > 0);
        assert(position < sources.site_count);

        const round = @divTrunc(position, caller_count);
        const round_count: u32 = @intCast(lent.len);

        return .{ .lent = lent[round % round_count], .target = position % caller_count };
    }

    fn write_callers(sources: *const Sources, gpa: Allocator, source: *std.ArrayList(u8)) !void {
        const syntax: Syntax = .of(sources.language);

        assert(source.items.len > 0);
        assert(sources.callers.len > 0);

        for (sources.callers, 0..) |*caller, index| {
            try source.print(gpa, "{s}f{d}{s}", .{ syntax.keyword, index, syntax.open });
            try source.appendSlice(gpa, syntax.writes.get(caller.write));

            for (caller.calls[0..caller.call_count]) |*call| {
                try source.print(gpa, "    f{d}({s}, {s}){s}\n", .{
                    call.target,
                    syntax.arguments.get(call.first),
                    syntax.arguments.get(call.second),
                    syntax.stop,
                });
            }

            try source.appendSlice(gpa, syntax.close);
        }
    }

    fn written(sources: *const Sources, gpa: Allocator) ![]u8 {
        const syntax: Syntax = .of(sources.language);

        assert(sources.callers.len > 0);
        assert(sources.site_count > 0);

        var source: std.ArrayList(u8) = .empty;
        errdefer source.deinit(gpa);

        try source.appendSlice(gpa, syntax.head);
        try sources.write_callers(gpa, &source);
        try source.appendSlice(gpa, syntax.check);

        for (0..sources.site_count) |position| {
            const site = sources.site_at(@intCast(position));

            try source.print(gpa, "{s}f{d}({s}, {s}){s}\n", .{
                syntax.site[0],
                site.target,
                syntax.arguments.get(site.lent[0]),
                syntax.arguments.get(site.lent[1]),
                syntax.site[1],
            });
        }

        try source.appendSlice(gpa, syntax.tail);

        return source.toOwnedSlice(gpa);
    }
};

const Syntax = struct {
    arguments: std.enums.EnumArray(Argument, []const u8),
    check: []const u8,
    close: []const u8,
    head: []const u8,
    keyword: []const u8,
    lent: []const [2]Argument,
    open: []const u8,
    site: [2][]const u8,
    stop: []const u8,
    tail: []const u8,
    writes: std.enums.EnumArray(Write, []const u8),

    fn of(language: Language) Syntax {
        assert(language.lexes());
        assert(std.mem.findScalar(Language, &languages, language) != null);

        return switch (language) {
            .go => syntax_go,
            .javascript => syntax_javascript,
            .odin => syntax_odin,
            .python => syntax_python,
            else => syntax_rust,
        };
    }
};

const Write = enum { first, none, outside, second };
const Places = std.StaticBitSet(place_count_max);
const ReturnedPlaces = std.enums.EnumSet(Place);
const call_count_max: u32 = 3;
const caller_count_max: u32 = 16;
const caller_count_random_max: u32 = 10;
const graph_count: u32 = 60;
const growth_count: u32 = 300;
const languages = [_]Language{ .go, .javascript, .odin, .python, .rust };
const lent_as_given = [_][2]Argument{.{ .first, .second }};

const lent_with_fresh_values = [_][2]Argument{
    .{ .first, .second },
    .{ .first, .fresh },
    .{ .fresh, .second },
};

const link_count: u32 = 16;

const linked_go: Linked = .{
    .head = "package main\n\ntype Held struct {\n    held *Held\n    n int\n}\n\n" ++
        "func write(held0 *Held) bool {\n",
    .language = .go,
    .link = "    held{d} := held{d}.held\n",
    .path = "links.go",
    .tail = "    return true\n}\n\nfunc check(given *Held) {\n    assert(write(given))\n}\n",
    .write = "    held{d}.held.n = 1\n",
};

const linked_javascript: Linked = .{
    .head = "function write(held0) {\n",
    .language = .javascript,
    .link = "    const held{d} = held{d}.held;\n",
    .path = "links.js",
    .tail = "    return true;\n}\n\nfunction check(given) {\n    assert(write(given));\n}\n",
    .write = "    held{d}.held.n = 1;\n",
};

const linked_python: Linked = .{
    .head = "def write(held0):\n",
    .language = .python,
    .link = "    held{d} = held{d}.held\n",
    .path = "links.py",
    .tail = "    return True\n\n\ndef check(given):\n    assert write(given)\n",
    .write = "    held{d}.held.n = 1\n",
};

const looped_go: Looped = .{
    .head = "package main\n\ntype Held struct {\n    n int\n}\n\n" ++
        "func write(given *Held) bool {\n    held := &Held{}\n    for range 2 {\n",
    .language = .go,
    .path = "loop.go",
    .round = "        held.n = 1\n        held = &Held{}\n",
    .tail = "    }\n    return true\n}\n\nfunc check(given *Held) {\n    assert(write(given))\n}\n",
};

const looped_javascript: Looped = .{
    .head = "function write(given) {\n    let held = {};\n    for (const item of given) {\n",
    .language = .javascript,
    .path = "loop.js",
    .round = "        held.n = item;\n        held = {};\n",
    .tail = "    }\n    return true;\n}\n\nfunction check(given) {\n    assert(write(given));\n}\n",
};

const looped_python: Looped = .{
    .head = "def write(given):\n    held = []\n    for item in given:\n",
    .language = .python,
    .path = "loop.py",
    .round = "        held.append(item)\n        held = []\n",
    .tail = "    return True\n\n\ndef check(given):\n    assert write(given)\n",
};

const place_count_max: u32 = caller_count_max * std.enums.values(Place).len;
const returner_count_max: u32 = 6;
const returner_languages = [_]Language{ .javascript, .python };

const syntax_go: Syntax = .{
    .arguments = .init(.{ .first = "a", .fresh = "[]int{1}", .second = "b" }),
    .check = "func check(a, b []int) {\n",
    .close = "    return true\n}\n\n",
    .head = "package main\n\nvar total int\n\n" ++
        "func assert(held bool) {\n    if !held {\n        panic(\"false\")\n    }\n}\n\n",
    .keyword = "func ",
    .lent = &lent_as_given,
    .open = "(a, b []int) bool {\n",
    .site = .{ "    assert(", ")" },
    .stop = "",
    .tail = "}\n",
    .writes = .init(.{
        .first = "    a[0] = 1\n",
        .none = "",
        .outside = "    total = 1\n",
        .second = "    b[0] = 1\n",
    }),
};

const syntax_javascript: Syntax = .{
    .arguments = .init(.{ .first = "a", .fresh = "[1]", .second = "b" }),
    .check = "function check(a, b) {\n",
    .close = "    return true;\n}\n\n",
    .head = "let total = 0;\n\n",
    .keyword = "function ",
    .lent = &lent_as_given,
    .open = "(a, b) {\n",
    .site = .{ "    assert(", ");" },
    .stop = ";",
    .tail = "}\n",
    .writes = .init(.{
        .first = "    a.push(1);\n",
        .none = "",
        .outside = "    total = 1;\n",
        .second = "    b.push(1);\n",
    }),
};

const syntax_odin: Syntax = .{
    .arguments = .init(.{ .first = "a", .fresh = "&Held{}", .second = "b" }),
    .check = "check :: proc(a, b: ^Held) {\n",
    .close = "    return true\n}\n\n",
    .head = "package main\n\nHeld :: struct {\n    n: int,\n}\n\ntotal: int\n\n",
    .keyword = "",
    .lent = &lent_as_given,
    .open = " :: proc(a, b: ^Held) -> bool {\n",
    .site = .{ "    assert(", ")" },
    .stop = "",
    .tail = "}\n",
    .writes = .init(.{
        .first = "    a.n = 1\n",
        .none = "",
        .outside = "    total = 1\n",
        .second = "    b.n = 1\n",
    }),
};

const syntax_python: Syntax = .{
    .arguments = .init(.{ .first = "a", .fresh = "[1]", .second = "b" }),
    .check = "def check(a, b):\n",
    .close = "    return True\n\n\n",
    .head = "total = 0\n\n\n",
    .keyword = "def ",
    .lent = &lent_as_given,
    .open = "(a, b):\n",
    .site = .{ "    assert ", "" },
    .stop = "",
    .tail = "",
    .writes = .init(.{
        .first = "    a.append(1)\n",
        .none = "",
        .outside = "    global total\n    total = 1\n",
        .second = "    b.append(1)\n",
    }),
};

const syntax_rust: Syntax = .{
    .arguments = .init(.{ .first = "a", .fresh = "&Cell::new(1)", .second = "b" }),
    .check = "fn check(a: &Cell<u32>, b: &Cell<u32>) {\n",
    .close = "    true\n}\n\n",
    .head = "use std::cell::Cell;\nuse std::sync::atomic::{AtomicU32, Ordering};\n\n" ++
        "static TOTAL: AtomicU32 = AtomicU32::new(0);\n\n",
    .keyword = "fn ",
    .lent = &lent_with_fresh_values,
    .open = "(a: &Cell<u32>, b: &Cell<u32>) -> bool {\n",
    .site = .{ "    assert!(", ");" },
    .stop = ";",
    .tail = "}\n",
    .writes = .init(.{
        .first = "    a.set(1);\n",
        .none = "",
        .outside = "    TOTAL.store(1, Ordering::Relaxed);\n",
        .second = "    b.set(1);\n",
    }),
};

fn GrowingType(comptime language: Language, comptime shape: Shape) type {
    return struct {
        fn source_of(gpa: Allocator, count: u32) anyerror![]u8 {
            assert(count > 1);
            assert(language.lexes());

            const callers = try shape.callers(gpa, count);
            defer gpa.free(callers);

            const sources: Sources = .{
                .callers = callers,
                .language = language,
                .site_count = count,
            };

            return sources.written(gpa);
        }
    };
}

fn LinkedType(comptime linked: *const Linked) type {
    return struct {
        fn source_of(gpa: Allocator, count: u32) anyerror![]u8 {
            assert(count > link_count);
            assert(linked.head.len > 0);

            var source: std.ArrayList(u8) = .empty;
            errdefer source.deinit(gpa);

            try source.appendSlice(gpa, linked.head);

            for (1..link_count + 1) |link| {
                try source.print(gpa, linked.link, .{ link, link - 1 });

                for (0..@divFloor(count, link_count)) |_| {
                    try source.print(gpa, linked.write, .{link});
                }
            }

            try source.appendSlice(gpa, linked.tail);

            return source.toOwnedSlice(gpa);
        }
    };
}

fn LoopedType(comptime looped: *const Looped) type {
    return struct {
        fn source_of(gpa: Allocator, count: u32) anyerror![]u8 {
            assert(count > 1);
            assert(looped.round.len > 0);

            var source: std.ArrayList(u8) = .empty;
            errdefer source.deinit(gpa);

            try source.appendSlice(gpa, looped.head);
            for (0..count) |_| try source.appendSlice(gpa, looped.round);
            try source.appendSlice(gpa, looped.tail);

            return source.toOwnedSlice(gpa);
        }
    };
}

fn expect_closure(sources: *const Sources) !u32 {
    const gpa = std.testing.allocator;

    assert(sources.callers.len > 0);
    assert(sources.site_count > 0);

    const source = try sources.written(gpa);
    defer gpa.free(source);

    var findings = try testing.analyze(assert_side_effects, sources.language, source);
    defer findings.deinit();

    const check = Syntax.of(sources.language).check;
    const closure: Closure = .of(sources.callers);
    var difference_count: u32 = 0;
    var offset = std.mem.findLast(u8, source, check).? + check.len;
    var reported_count: u32 = 0;

    for (0..sources.site_count) |position| {
        const end = std.mem.findScalarPos(u8, source, offset, '\n').?;

        const reported = for (0..findings.count()) |index| {
            const at = findings.span(@intCast(index)).offset;
            const is_inside = at >= offset and at < end;
            if (is_inside) break true;
        } else false;

        if (reported) reported_count += 1;

        if (reported != sources.reports(&closure, sources.site_at(@intCast(position)))) {
            std.debug.print("reports {}: {s}\n", .{ reported, source[offset..end] });
            difference_count += 1;
        }

        offset = end + 1;
    }

    errdefer std.debug.print("{t}\n{s}\n", .{ sources.language, source });

    try std.testing.expectEqual(@as(u32, 0), difference_count);
    try std.testing.expectEqual(findings.count(), reported_count);

    return reported_count;
}

fn expect_returned(sources: *const ReturnerSources) !u32 {
    const gpa = std.testing.allocator;

    assert(sources.returners.len > 0);
    assert(sources.returners.len <= returner_count_max);

    const source = try sources.written(gpa);
    defer gpa.free(source);

    errdefer std.debug.print("{t}\n{s}\n", .{ sources.language, source });

    var findings = try testing.analyze(assert_side_effects, sources.language, source);
    defer findings.deinit();

    const check = Syntax.of(sources.language).check;
    var expected_count: u32 = 0;
    var offset = std.mem.findLast(u8, source, check).? + check.len;

    for (0..sources.returners.len) |index| {
        for ([_]Place{ .first, .second }) |place| {
            const end = std.mem.findScalarPos(u8, source, offset, '\n').?;

            const reported = for (0..findings.count()) |position| {
                const at = findings.span(@intCast(position)).offset;
                const is_inside = at >= offset and at < end;
                if (is_inside) break true;
            } else false;

            errdefer std.debug.print("{s}\n", .{source[offset..end]});

            const expected = sources.reports(@intCast(index), place);

            try std.testing.expectEqual(expected, reported);

            if (expected) expected_count += 1;

            offset = end + 1;
        }
    }

    try std.testing.expectEqual(expected_count, findings.count());

    return expected_count;
}

fn place_lent(argument: Argument) ?Place {
    assert(std.enums.values(Argument).len == 3);
    assert(std.enums.tagName(Argument, argument) != null);

    return switch (argument) {
        .first => .first,
        .fresh => null,
        .second => .second,
    };
}

fn place_written(write: Write) ?Place {
    assert(std.enums.values(Write).len == 4);
    assert(std.enums.tagName(Write, write) != null);

    return switch (write) {
        .first => .first,
        .none => null,
        .outside => .outside,
        .second => .second,
    };
}

fn position_of(caller: u32, place: Place) u32 {
    const place_count: u32 = std.enums.values(Place).len;

    assert(caller < caller_count_max);
    assert(@backingInt(place) < place_count);

    return caller * place_count + @backingInt(place);
}

test "a chain, a hub, a ring, and a star of calls all reach their one writer" {
    const gpa = std.testing.allocator;

    for (std.enums.values(Shape)) |shape| {
        const callers = try shape.callers(gpa, caller_count_max);
        defer gpa.free(callers);

        const count: u32 = @intCast(callers.len);

        for (languages) |language| {
            const sources: Sources = .{
                .callers = callers,
                .language = language,
                .site_count = count,
            };

            try std.testing.expectEqual(count, try expect_closure(&sources));
        }

        for (callers) |*caller| caller.write = .none;

        for (languages) |language| {
            const sources: Sources = .{
                .callers = callers,
                .language = language,
                .site_count = count,
            };

            try std.testing.expectEqual(@as(u32, 0), try expect_closure(&sources));
        }
    }
}

test "random calls report exactly when the closure of the calls reaches a write" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const generator = random.random();
    var reported_count: u32 = 0;
    var site_count: u32 = 0;

    for (0..graph_count) |_| {
        const count = 1 + generator.uintLessThan(u32, caller_count_random_max);
        var callers: [caller_count_random_max]Caller = undefined;

        for (callers[0..count]) |*caller| caller.* = .random(generator, count);

        for (languages) |language| {
            const lent_count: u32 = @intCast(Syntax.of(language).lent.len);

            const sources: Sources = .{
                .callers = callers[0..count],
                .language = language,
                .site_count = count * lent_count,
            };

            reported_count += try expect_closure(&sources);
            site_count += sources.site_count;
        }
    }

    try std.testing.expect(reported_count > @divTrunc(site_count, 10));
    try std.testing.expect(reported_count < site_count - @divTrunc(site_count, 10));
}

test "a write through a returned value reports exactly when outer state can be returned" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const generator = random.random();
    var reported_count: u32 = 0;
    var site_count: u32 = 0;

    for (0..graph_count) |_| {
        const count = 1 + generator.uintLessThan(u32, returner_count_max);
        var returners: [returner_count_max]Returner = undefined;

        for (returners[0..count]) |*returner| {
            returner.* = .{
                .otherwise = .random(generator, count),
                .returned = .random(generator, count),
            };
        }

        for (returner_languages) |language| {
            reported_count += try expect_returned(&.{
                .language = language,
                .returners = returners[0..count],
            });

            site_count += count * 2;
        }
    }

    try std.testing.expect(reported_count > @divTrunc(site_count, 10));
    try std.testing.expect(reported_count < site_count - @divTrunc(site_count, 10));
}

test "the writes through a chain of names are traced in time proportional to their count" {
    inline for (.{ &linked_go, &linked_javascript, &linked_python }) |linked| {
        try testing.expect_linear(&.{
            .code = "TS036",
            .count = growth_count,
            .language = linked.language,
            .path = linked.path,
            .source_of = LinkedType(linked).source_of,
        });
    }
}

test "the writes of a loop are traced in time proportional to their count" {
    inline for (.{ &looped_go, &looped_javascript, &looped_python }) |looped| {
        try testing.expect_linear(&.{
            .code = "TS036",
            .count = growth_count,
            .language = looped.language,
            .path = looped.path,
            .source_of = LoopedType(looped).source_of,
        });
    }
}

test "the writers of a file are found in time proportional to its calls" {
    inline for (.{ Shape.ring, Shape.star }) |shape| {
        try testing.expect_linear(&.{
            .code = "TS036",
            .count = growth_count,
            .language = .python,
            .path = "calls.py",
            .source_of = GrowingType(.python, shape).source_of,
        });
    }

    inline for (.{ Shape.chain, Shape.hub }) |shape| {
        try testing.expect_linear(&.{
            .code = "TS036",
            .count = growth_count,
            .language = .rust,
            .path = "calls.rs",
            .source_of = GrowingType(.rust, shape).source_of,
        });
    }
}
