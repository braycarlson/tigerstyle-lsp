const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const fuzz = @import("../testing/fuzz.zig");
const languages = @import("../linter/languages.zig");

const Slot = enum {
    full,
    subject,
    twin,
};

const Coverage = struct {
    fired: u128,
    parsed: u32,
    sources: u32,

    const empty: Coverage = .{ .fired = 0, .parsed = 0, .sources = 0 };

    fn add(coverage: *Coverage, rules: *const Rules, document: *const Document) void {
        assert(coverage.parsed <= coverage.sources);

        coverage.sources += 1;

        for (document.state.diagnostics.slice()) |diagnostic| {
            if (std.mem.eql(u8, diagnostic.code, Analysis.code_unnamed)) return;

            const index = rules.registry.index_of(diagnostic.code) orelse continue;

            coverage.fired |= @as(u128, 1) << @intCast(index);
        }

        coverage.parsed += 1;

        assert(coverage.parsed <= coverage.sources);
    }
};

const Harness = struct {
    analysis: Analysis,
    documents: std.EnumArray(Slot, Document),
    rules: Rules,

    fn init(harness: *Harness, gpa: std.mem.Allocator, io: std.Io) !void {
        harness.rules = try .init(gpa);

        try harness.analysis.init(gpa, io, &limits.analysis());

        for (std.enums.values(Slot)) |slot| {
            harness.documents.set(slot, try .init(gpa, &limits.document()));
        }

        assert(harness.rules.count() > 0);
    }

    fn deinit(harness: *Harness, gpa: std.mem.Allocator) void {
        assert(harness.rules.count() > 0);

        for (std.enums.values(Slot)) |slot| harness.documents.getPtr(slot).deinit(gpa);

        harness.analysis.deinit(gpa);
        harness.rules.deinit(gpa);
        harness.* = undefined;
    }

    fn analyzed(
        harness: *Harness,
        slot: Slot,
        language: Language,
        enabled: u128,
        source: []const u8,
    ) bool {
        assert(languages.linted_set.contains(language));
        assert(source.len <= limits.file_bytes_max);

        const document = harness.documents.getPtr(slot);

        document.state.diagnostics.clear();
        document.state.language = language;
        document.file.uri_set(uri_of(language)) catch unreachable;

        document.file.text_replace(source) catch |err| switch (err) {
            error.LinesExhausted, error.TextExhausted, error.UTF8Invalid => return false,
        };

        var settings = Settings.default;

        settings.rules = .of_bits(enabled);

        harness.analysis.run(document.entry(), &harness.rules, &settings);

        return true;
    }

    fn check(harness: *Harness, language: Language, selection: u128, source: []const u8) bool {
        assert(languages.linted_set.contains(language));
        assert(source.len <= limits.file_bytes_max);

        const registered = registered_mask(&harness.rules);
        const chosen = selection & registered;
        if (!harness.analyzed(.subject, language, chosen, source)) return false;

        const twin_analyzed = harness.analyzed(.twin, language, chosen, source);

        assert(twin_analyzed);

        const subject = harness.documents.getPtr(.subject);

        spans_check(subject, source);
        answers_check(.{ .left = subject, .right = harness.documents.getPtr(.twin) });

        const full_analyzed = harness.analyzed(.full, language, registered, source);

        assert(full_analyzed);

        subset_check(.{ .full = harness.documents.getPtr(.full), .subject = subject });

        return true;
    }
};

const Samples = std.EnumArray(Language, []const Mutation.Sample);
const log = std.log.scoped(.fuzz);
const Analysis = @import("analysis.zig");
const Document = @import("../linter/document.zig");
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const Mutation = @import("../testing/mutation.zig");
const PRNG = scylla.testing.PRNG;
const Rules = @import("../rules.zig");
const Settings = @import("../linter/settings.zig");
const StaticAllocator = scylla.StaticAllocator;
const event_count_default: u32 = 1_024;
const fixture_count_max: u32 = 1_024;
const fixtures_root = "tests/fixtures/matrix";
const fragments_chance: u32 = 4;
const rule_count_fired_min = 50;

const limits: Limits = limits: {
    var held = Limits.default;

    held.call_edge_count_max = 1_024;
    held.depth_max = 32;
    held.diagnostic_count_max = 256;
    held.document_count_max = 4;
    held.file_bytes_max = 4_096;
    held.file_line_count_max = 512;
    held.fix_edit_count_max = 256;
    held.front.node_count_max = 1_024;
    held.front.token_count_max = 4_096;
    held.function_count_max = 256;
    held.suppression_count_max = 256;

    break :limits held;
};

const fragments = [_][]const u8{
    "fn",
    "def",
    "func",
    "proc",
    "const",
    "let",
    "var",
    "if",
    "else",
    "for",
    "while",
    "loop",
    "return",
    "assert",
    "try",
    "catch",
    "except",
    "class",
    "struct",
    "import",
    "(",
    ")",
    "{",
    "}",
    "[",
    "]",
    ";",
    ",",
    ".",
    ":",
    "=",
    "==",
    "!=",
    "&&",
    "||",
    "and",
    "or",
    "not",
    "+",
    "-",
    "*",
    "/",
    "\"",
    "'",
    "`",
    "//",
    "#",
    "/*",
    "*/",
    "\n",
    " ",
    "    ",
    "\t",
    "\r\n",
    "0",
    "1.5",
    "value",
    "x",
    "maxVal",
    "\u{e9}",
};

comptime {
    assert(limits.file_bytes_max >= 1_024);
    assert(fragments.len > 32);
}

pub fn main(gpa: std.mem.Allocator, io: std.Io, arguments: fuzz.Arguments) !void {
    if (arguments.events_max) |events_max| assert(events_max > 0);

    const coverage = try fuzzed(gpa, io, arguments);

    log.info("{d} of {d} sources parsed and {d} rules reported", .{
        coverage.parsed,
        coverage.sources,
        @popCount(coverage.fired),
    });
}

fn fuzzed(gpa: std.mem.Allocator, io: std.Io, arguments: fuzz.Arguments) !Coverage {
    if (arguments.events_max) |events_max| assert(events_max > 0);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var static_allocator: StaticAllocator = .init(gpa);
    defer static_allocator.deinit();

    const static = static_allocator.allocator();
    const harness = try gpa.create(Harness);
    defer gpa.destroy(harness);

    try harness.init(static, io);
    defer harness.deinit(static);

    const mutation = try gpa.create(Mutation);
    defer gpa.destroy(mutation);

    mutation.* = try .init(static, limits.file_bytes_max);
    defer mutation.deinit(static);

    var source_buffer: [limits.file_bytes_max]u8 = undefined;

    static_allocator.transition_from_init_to_static();
    defer static_allocator.transition_from_static_to_deinit();

    var coverage: Coverage = .empty;
    var prng = PRNG.init(arguments.seed);
    const events_max = arguments.events_max orelse event_count_default;
    const samples = try samples_read(arena.allocator(), io);

    for (0..events_max) |_| {
        const language = languages.linted[prng.index(languages.linted.len)];
        const selection = @as(u128, prng.int(u64)) << 64 | prng.int(u64);

        const source = if (prng.index(fragments_chance) == 0)
            fuzz.source_generate(&prng, &fragments, &source_buffer)
        else
            mutation.mutated(&prng, samples.get(language)).source;

        if (harness.check(language, selection, source)) {
            coverage.add(&harness.rules, harness.documents.getPtrConst(.full));
        }
    }

    return coverage;
}

fn samples_read(arena: std.mem.Allocator, io: std.Io) !Samples {
    var samples: Samples = .initFill(&.{});

    for (languages.linted) |language| {
        const path = try arena.print("{s}/{s}", .{ fixtures_root, @tagName(language) });
        const names = try names_read(arena, io, path);
        const held = try arena.alloc(Mutation.Sample, names.len);
        var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = false });
        defer directory.close(io);

        for (names, held) |name, *sample| {
            const limit: std.Io.Limit = .limited(limits.file_bytes_max);
            const source = try directory.readFileAlloc(io, name, arena, limit);

            sample.* = .{ .language = language, .source = source };
        }

        assert(held.len > 0);

        samples.set(language, held);
    }

    return samples;
}

fn names_read(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    assert(std.mem.startsWith(u8, path, fixtures_root));

    var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer directory.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var entries = directory.iterate();

    for (0..fixture_count_max) |_| {
        const entry = try entries.next(io) orelse break;
        if (entry.kind != .file) continue;

        try names.append(arena, try arena.dupe(u8, entry.name));
    }

    std.mem.sort([]const u8, names.items, {}, name_before);

    assert(names.items.len < fixture_count_max);

    return names.items;
}

fn name_before(context: void, left: []const u8, right: []const u8) bool {
    assert(@TypeOf(context) == void);
    assert(left.len > 0);
    assert(right.len > 0);

    return std.mem.order(u8, left, right) == .lt;
}

fn uri_of(language: Language) []const u8 {
    assert(languages.linted_set.contains(language));

    return switch (language) {
        .css, .markup => unreachable,
        .go => "file:///fuzz/source.go",
        .javascript => "file:///fuzz/source.js",
        .odin => "file:///fuzz/source.odin",
        .python => "file:///fuzz/source.py",
        .rust => "file:///fuzz/source.rs",
        .typescript => "file:///fuzz/source.ts",
        .zig => "file:///fuzz/source.zig",
    };
}

fn registered_mask(rules: *const Rules) u128 {
    const count = rules.count();

    assert(count > 0);
    assert(count < 128);

    return (@as(u128, 1) << @intCast(count)) - 1;
}

fn spans_check(document: *const Document, source: []const u8) void {
    const diagnostics = document.state.diagnostics.slice();

    assert(document.file.text_count() == source.len);

    for (diagnostics) |diagnostic| {
        const start = diagnostic.span.offset;
        const end = diagnostic.span.end();

        assert(end <= source.len);
        assert(boundary_is(source, start));
        assert(boundary_is(source, end));

        round_trip_check(document, start);
        round_trip_check(document, end);
    }
}

fn boundary_is(source: []const u8, offset: u32) bool {
    assert(offset <= source.len);

    if (offset == source.len) return true;
    return source[offset] & 0xc0 != 0x80;
}

fn round_trip_check(document: *const Document, offset: u32) void {
    assert(offset <= document.file.text_count());

    const position = document.file.point_of(offset);

    assert(document.file.offset_of(position).? == offset);
}

fn answers_check(options: struct { left: *const Document, right: *const Document }) void {
    assert(options.left != options.right);

    const first = options.left.state.diagnostics.slice();
    const second = options.right.state.diagnostics.slice();

    assert(first.len == second.len);

    for (first, second) |one, other| {
        assert(std.mem.eql(u8, one.code, other.code));
        assert(one.span.offset == other.span.offset);
        assert(one.span.length == other.span.length);
    }
}

fn subset_check(options: struct { full: *const Document, subject: *const Document }) void {
    assert(options.full != options.subject);

    const everything = options.full.state.diagnostics.slice();
    const chosen = options.subject.state.diagnostics.slice();

    if (options.full.state.diagnostics.is_overflowed()) return;

    for (chosen) |diagnostic| {
        var found = false;

        for (everything) |other| {
            if (!std.mem.eql(u8, other.code, diagnostic.code)) continue;
            if (other.span.offset != diagnostic.span.offset) continue;

            found = true;

            break;
        }

        assert(found);
    }
}

test "analysis fuzz smoke" {
    try main(std.testing.allocator, std.testing.io, .{ .events_max = 64, .seed = 123 });
}

test "most fuzzed sources parse and most rules report on them" {
    const arguments: fuzz.Arguments = .{ .events_max = 2_048, .seed = 123 };
    const coverage = try fuzzed(std.testing.allocator, std.testing.io, arguments);

    try std.testing.expect(coverage.parsed * 2 > coverage.sources);
    try std.testing.expect(@popCount(coverage.fired) >= rule_count_fired_min);
}
