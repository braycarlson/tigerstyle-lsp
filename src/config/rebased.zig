const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const GlobError = scylla.glob.Error;
const Patterns = scylla.glob.Patterns;

count: u32,
literal_count: u32,
position: u32,
segments: [segment_count_max][]const u8,
states: u64,
whole: bool,

const Rebased = @This();

pub const Options = struct {
    declaring: []const u8,
    pattern: []const u8,
    root: []const u8,
};

pub const Matcher = struct {
    patterns: *Patterns,
    scratch: *Patterns.Scratch,

    fn accepts(
        matcher: *const Matcher,
        options: *const struct { glob: []const u8, name: []const u8 },
    ) GlobError!bool {
        assert(options.glob.len > 0);
        assert(options.name.len > 0);

        const first = matcher.patterns.count();
        defer matcher.patterns.truncate(first);

        try matcher.patterns.push_anchored(options.glob);

        const rows = scylla.Span.between(.{ .start = first, .stop = matcher.patterns.count() });

        return matcher.patterns.matches_within(matcher.scratch, rows, options.name);
    }
};

const deep = "**";
const escaped_bytes = "*?[]{}\\";
const everything = "./" ++ deep;
const path_separators = if (scylla.path.platform_native == .windows) "/\\" else "/";
const segment_count_max: u32 = 63;

pub fn applies(pattern: []const u8) bool {
    assert(pattern.len > 0);
    assert(pattern.len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, pattern, "./")) return true;

    const held = std.mem.trimEnd(u8, pattern, "/");

    return std.mem.findScalar(u8, held, '/') != null;
}

pub fn init(rebased: *Rebased, options: *const Options, matcher: *const Matcher) GlobError!void {
    assert(applies(options.pattern));
    assert(options.declaring.len > 0);
    assert(options.root.len > 0);

    rebased.* = .{
        .count = 0,
        .literal_count = 0,
        .position = 0,
        .segments = undefined,
        .states = 1,
        .whole = false,
    };

    try rebased.segments_push(&.{ .separators = path_separators, .text = options.declaring });

    rebased.literal_count = rebased.count;

    try rebased.segments_push(&.{ .separators = "/", .text = options.pattern });

    var names = std.mem.tokenizeAny(u8, options.root, path_separators);

    for (0..options.root.len) |_| {
        const name = names.next() orelse break;

        try rebased.descend(name, matcher);
    }

    if (rebased.holds(rebased.count)) rebased.whole = true;
}

pub fn variant_count(patterns: *Patterns, pattern: []const u8) GlobError!u32 {
    assert(pattern.len > 0);

    patterns.pending.clear();
    patterns.spans.clear();
    patterns.work.clear();

    try scylla.glob.engine.expand(
        pattern,
        &.{ .pending = &patterns.pending, .spans = &patterns.spans, .work = &patterns.work },
        &patterns.diagnostic,
    );

    const count = patterns.spans.count();

    assert(count <= scylla.glob.engine.variant_count_max);

    return count;
}

pub fn variant_of(
    patterns: *Patterns,
    pattern: []const u8,
    index: u32,
    buffer: []u8,
) GlobError![]const u8 {
    assert(buffer.len > 0);
    assert(pattern.len > 0);

    const count = try variant_count(patterns, pattern);

    assert(index < count);

    const span = patterns.spans.get(index);
    const text = patterns.work.const_slice()[span.start..span.end];
    if (text.len == 0) return error.Empty;
    if (text.len > buffer.len) return error.BytesExhausted;

    @memcpy(buffer[0..text.len], text);

    return buffer[0..text.len];
}

fn segments_push(
    rebased: *Rebased,
    options: *const struct { separators: []const u8, text: []const u8 },
) GlobError!void {
    assert(options.text.len > 0);
    assert(options.separators.len > 0);

    var parts = std.mem.tokenizeAny(u8, options.text, options.separators);

    for (0..options.text.len + 1) |_| {
        const part = parts.next() orelse break;
        if (std.mem.eql(u8, part, ".")) continue;

        if (std.mem.eql(u8, part, "..")) {
            rebased.count -|= 1;
            rebased.literal_count = @min(rebased.literal_count, rebased.count);

            continue;
        }

        if (rebased.count == segment_count_max) return error.PatternsExhausted;

        rebased.segments[rebased.count] = part;
        rebased.count += 1;
    }

    assert(rebased.literal_count <= rebased.count);
}

fn descend(rebased: *Rebased, name: []const u8, matcher: *const Matcher) GlobError!void {
    assert(name.len > 0);
    assert(rebased.count <= segment_count_max);

    var held = rebased.states;
    var reached: u64 = 0;

    for (0..rebased.count + 1) |index| {
        const position: u32 = @intCast(index);
        if (held & bit(position) == 0) continue;

        if (position == rebased.count) {
            rebased.whole = true;

            continue;
        }

        const segment = rebased.segments[position];

        if (position < rebased.literal_count) {
            if (std.mem.eql(u8, segment, name)) reached |= bit(position + 1);
        } else if (std.mem.eql(u8, segment, deep)) {
            held |= bit(position + 1);
            reached |= bit(position);
        } else {
            if (try matcher.accepts(&.{ .glob = segment, .name = name })) {
                reached |= bit(position + 1);
            }
        }
    }

    rebased.states = reached;
}

fn bit(position: u32) u64 {
    assert(position <= segment_count_max);

    const held = @as(u64, 1) << @intCast(position);

    assert(held != 0);

    return held;
}

fn holds(rebased: *const Rebased, position: u32) bool {
    assert(position <= rebased.count);
    assert(rebased.count <= segment_count_max);

    return rebased.states & bit(position) != 0;
}

pub fn more(rebased: *const Rebased) bool {
    assert(rebased.position <= rebased.count);
    assert(rebased.count <= segment_count_max);

    if (rebased.whole) return true;

    for (rebased.position..rebased.count) |position| {
        if (rebased.holds(@intCast(position))) return true;
    }

    return false;
}

pub fn next(rebased: *Rebased, buffer: []u8) GlobError![]const u8 {
    assert(buffer.len > everything.len);
    assert(rebased.more());

    if (rebased.whole) {
        rebased.whole = false;
        rebased.states = 0;

        return everything;
    }

    for (rebased.position..rebased.count) |index| {
        const position: u32 = @intCast(index);
        if (!rebased.holds(position)) continue;

        rebased.position = position + 1;

        return rebased.written(position, buffer);
    }

    unreachable;
}

fn written(rebased: *const Rebased, first: u32, buffer: []u8) GlobError![]const u8 {
    assert(buffer.len > 0);
    assert(first < rebased.count);
    assert(rebased.literal_count <= rebased.count);

    var writer: std.Io.Writer = .fixed(buffer);

    writer.writeByte('.') catch return error.BytesExhausted;

    for (rebased.segments[first..rebased.count], first..) |segment, position| {
        writer.writeByte('/') catch return error.BytesExhausted;

        for (segment) |byte| {
            const literal = position < rebased.literal_count;
            const escaped = literal and std.mem.findScalar(u8, escaped_bytes, byte) != null;

            if (escaped) writer.writeByte('\\') catch return error.BytesExhausted;

            writer.writeByte(byte) catch return error.BytesExhausted;
        }
    }

    const text = writer.buffered();

    assert(text.len > 2);

    return text;
}

test "a pattern moves from the directory that declares it to the root it is read from" {
    const gpa = std.testing.allocator;
    var fixture: Fixture = try .init(gpa);
    defer fixture.deinit(gpa);

    const cases = [_]struct { options: Options, expected: []const []const u8 }{
        .{
            .options = .{ .declaring = "/w/base", .pattern = "sub/**", .root = "/w/proj" },
            .expected = &.{},
        },
        .{
            .options = .{ .declaring = "/w", .pattern = "proj/sub/*.py", .root = "/w/proj" },
            .expected = &.{"./sub/*.py"},
        },
        .{
            .options = .{ .declaring = "/w", .pattern = "p[a-r]oj/sub", .root = "/w/proj" },
            .expected = &.{"./sub"},
        },
        .{
            .options = .{ .declaring = "/w", .pattern = "**/proj/sub", .root = "/w/proj" },
            .expected = &.{ "./**/proj/sub", "./sub" },
        },
        .{
            .options = .{ .declaring = "/w", .pattern = "*/sub", .root = "/w/a/b" },
            .expected = &.{},
        },
        .{
            .options = .{ .declaring = "/w", .pattern = "./proj", .root = "/w/proj" },
            .expected = &.{"./**"},
        },
        .{
            .options = .{ .declaring = "/w", .pattern = "./a", .root = "/w/a/b" },
            .expected = &.{"./**"},
        },
        .{
            .options = .{ .declaring = "/w/a{1}/b", .pattern = "/sub", .root = "/w" },
            .expected = &.{"./a\\{1\\}/b/sub"},
        },
        .{
            .options = .{ .declaring = "/w/base", .pattern = "../proj/gen", .root = "/w/proj" },
            .expected = &.{"./gen"},
        },
        .{
            .options = .{ .declaring = "/w/base", .pattern = "./gen", .root = "/" },
            .expected = &.{"./w/base/gen"},
        },
        .{
            .options = .{ .declaring = "C:/w", .pattern = "proj/sub/*.py", .root = "C:/w/proj" },
            .expected = &.{"./sub/*.py"},
        },
        .{
            .options = .{ .declaring = "D:/w", .pattern = "proj/sub/*.py", .root = "C:/w/proj" },
            .expected = &.{},
        },
    };

    for (cases) |case| try fixture.expect(&case.options, case.expected);
}

const Fixture = struct {
    patterns: Patterns,
    scratch: Patterns.Scratch,

    fn init(gpa: std.mem.Allocator) !Fixture {
        var patterns: Patterns = try .init(gpa, .{
            .byte_count_max = 1_024,
            .class_count_max = 32,
            .pattern_count_max = 32,
        });

        errdefer patterns.deinit(gpa);

        const scratch = try patterns.scratch_init(gpa);

        assert(patterns.count() == 0);

        return .{ .patterns = patterns, .scratch = scratch };
    }

    fn deinit(fixture: *Fixture, gpa: std.mem.Allocator) void {
        assert(fixture.patterns.count() == 0);

        fixture.scratch.deinit(gpa);
        fixture.patterns.deinit(gpa);
        fixture.* = undefined;
    }

    fn expect(
        fixture: *Fixture,
        options: *const Options,
        expected: []const []const u8,
    ) !void {
        const matcher: Matcher = .{ .patterns = &fixture.patterns, .scratch = &fixture.scratch };
        var rebased: Rebased = undefined;
        var buffer: [256]u8 = undefined;

        try rebased.init(options, &matcher);

        for (expected) |text| {
            const found = try rebased.next(&buffer);

            try std.testing.expectEqualStrings(text, found);
        }

        try std.testing.expect(!rebased.more());
    }
};

test "a bare name keeps its reading at every depth" {
    const bare = [_][]const u8{ "venv", "*.pyc", "build/", "{a,b}" };
    const anchored = [_][]const u8{ "./venv", "/venv", "a/b", "a/b/", "**/b" };

    for (bare) |pattern| try std.testing.expect(!applies(pattern));
    for (anchored) |pattern| try std.testing.expect(applies(pattern));
}
