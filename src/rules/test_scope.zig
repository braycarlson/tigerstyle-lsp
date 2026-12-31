const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const bounded_queues = @import("memory.zig").bounded_queues;
const no_dynamic_alloc = @import("memory.zig").no_dynamic_alloc;
const scan = scylla.scan;
const testing = @import("testing.zig");
const Context = @import("context.zig");
const Frame = @import("frame.zig");
const Settings = @import("../linter.zig").Settings;
const Span = scylla.Span;
const View = scylla.View;

reach: TestReach,
state: State,

const TestScope = @This();

pub const State = enum {
    built,
    failed,
    unbuilt,
};

const TestReach = struct {
    count: u32,
    reached: std.bit_set.Static(test_reach_tops_max),
    sorted: bool,
    tops: [test_reach_tops_max]TestTop,

    fn build(reach: *TestReach, context: *const Context) bool {
        reach.count = 0;
        reach.reached = .empty;
        reach.sorted = true;

        if (context.front.bindings().scope_count() == 0) return true;
        if (!reach.collect(context)) return false;

        for (0..test_reach_passes_max) |_| {
            if (!reach.widen(context)) break;
        }

        assert(reach.count <= test_reach_tops_max);
        assert(reach.reached.count() <= reach.count);

        return true;
    }

    fn collect(reach: *TestReach, context: *const Context) bool {
        const bindings = context.front.bindings();
        var scoped = bindings.members_of(0);

        for (0..bindings.count()) |_| {
            const index = scoped.next() orelse break;

            assert(index < bindings.count());

            const binding = bindings.at(index);

            switch (binding.class) {
                .constant, .function, .local, .type => {},
                .field, .import, .method, .other, .parameter, .variant => continue,
            }

            if (binding.node >= context.front.node_count()) continue;
            if (reach.count == test_reach_tops_max) return false;

            const span = context.view(binding.node).span();

            if (reach.count > 0) {
                if (span.offset < reach.tops[reach.count - 1].span.offset) reach.sorted = false;
            }

            reach.tops[reach.count] = .{ .binding = index, .span = span };
            reach.count += 1;
        }

        assert(reach.count <= test_reach_tops_max);

        return true;
    }

    fn widen(reach: *TestReach, context: *const Context) bool {
        var widened = false;

        assert(reach.count <= test_reach_tops_max);

        for (reach.tops[0..reach.count], 0..) |top, position| {
            if (reach.reached.isSet(position)) continue;
            if (Context.declares_publicly(context, top.binding)) continue;
            if (!reach.referenced_from_tests(context, top)) continue;

            reach.reached.set(position);
            widened = true;
        }

        assert(reach.reached.count() <= reach.count);

        return widened;
    }

    fn referenced_from_tests(reach: *const TestReach, context: *const Context, top: TestTop) bool {
        const bindings = context.front.bindings();

        assert(top.binding < bindings.count());
        assert(top.span.end() <= context.source.len);

        var references = bindings.references_of(top.binding);
        var referenced = false;

        for (0..bindings.reference_count()) |_| {
            const reference = references.next() orelse return referenced;
            const at = reference.name.offset;
            if (top.span.contains(at)) continue;
            if (!reach.tested_at(context, at)) return false;

            referenced = true;
        }

        return referenced;
    }

    fn tested_at(reach: *const TestReach, context: *const Context, offset: u32) bool {
        assert(offset <= context.source.len);
        assert(reach.count <= test_reach_tops_max);

        if (reach.covers(context, offset)) return true;
        return inside_a_test_body(context, offset);
    }

    fn covers(reach: *const TestReach, context: *const Context, offset: u32) bool {
        assert(offset <= context.source.len);
        assert(reach.count <= test_reach_tops_max);

        const position = reach.top_at(context, offset) orelse return false;

        assert(position < reach.count);

        return reach.reached.isSet(position);
    }

    fn top_at(reach: *const TestReach, context: *const Context, offset: u32) ?u32 {
        assert(offset <= context.source.len);
        assert(reach.count <= test_reach_tops_max);

        const tops = reach.tops[0..reach.count];

        if (!reach.sorted) {
            for (tops, 0..) |top, position| {
                if (top.span.contains(offset)) return @intCast(position);
            }

            return null;
        }

        const after = std.sort.partitionPoint(TestTop, tops, offset, TestTop.starts_by);

        assert(after <= tops.len);

        if (after == 0) return null;
        if (!tops[after - 1].span.contains(offset)) return null;
        return @intCast(after - 1);
    }
};

const TestTop = struct {
    binding: u32,
    span: Span,

    fn starts_by(offset: u32, top: TestTop) bool {
        assert(top.span.length > 0);

        return top.span.offset <= offset;
    }
};

pub const unbuilt: TestScope = .{ .reach = undefined, .state = .unbuilt };
const fixture_directories = [_][]const u8{ ".snapshots", "__snapshots__", "snapshots", "testdata" };
const fixture_roots = [_][]const u8{ "__tests__", "spec", "test", "tests" };
const test_attributes = [_][]const u8{ "#[test]", "@(test)", "cfg(test)" };
const test_calls = [_][]const u8{ "bench", "describe", "it", "test" };
const test_case_suffix = "TestCase";

const test_directories = [_][]const u8{
    "__tests__",
    "bench",
    "benches",
    "benchmarks",
    "spec",
    "test",
    "tests",
};

const test_file_markers = [_][]const u8{ ".test.", ".spec." };
const test_file_suffixes = [_][]const u8{ "_test.go", "_test.py", "_test.zig", "_test.odin" };
const test_function_prefixes = [_][]const u8{ "Benchmark", "Test", "bench", "test" };
const test_module_extension = ".py";
const test_module_names = [_][]const u8{ "conftest.py", "tests.py" };
const test_module_prefix = "test_";
const test_reach_passes_max: u32 = 16;
const test_reach_tops_max: u32 = 1_024;
const test_support_directories = [_][]const u8{"testing"};
const test_word = "test";

pub fn covers(scope: *TestScope, context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    const path = project_path_of(context);

    if (names_a_test_path(path)) return true;
    if (names_a_test_support_path(path)) return true;
    if (inside_a_test_body(context, offset)) return true;
    return scope.only_tests_reach(context, offset);
}

pub fn only_tests_reach(scope: *TestScope, context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (!context.conventions.declarations_spell_visibility) return false;

    if (scope.state == .unbuilt) {
        scope.state = if (scope.reach.build(context)) .built else .failed;
    }

    assert(scope.state != .unbuilt);

    if (scope.state == .failed) return false;
    return scope.reach.covers(context, offset);
}

pub fn holds(context: *const Context, offset: u32) bool {
    const scope = &context.indexes.?.test_scope;

    assert(offset <= context.source.len);

    const covered = scope.covers(context, offset);

    if (scope.state == .unbuilt) {
        assert(covered or !context.conventions.declarations_spell_visibility);
    }

    return covered;
}

pub fn file_is_a_fixture(context: *const Context) bool {
    const path = project_path_of(context);

    if (names_a_fixture_path(path)) return true;
    if (!path_holds_a_segment(path, &fixture_roots)) return false;
    return !file_holds_a_test(context);
}

fn project_path_of(context: *const Context) []const u8 {
    const held = context.settings.project_path;

    assert(held.len <= std.math.maxInt(u32));

    if (held.len > 0) return held;
    return context.path;
}

pub fn nests_a_test(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    if (context.front.language != .zig) return false;

    var frames = Frame.covering_in(context, .function, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;

        assert(covering.frame.covers(token));

        if (covering.view.zig.kind() == .test_decl) return true;
    }

    return false;
}

fn names_a_fixture_path(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    const named = path_holds_a_segment(path, &fixture_directories);

    if (named) assert(path.len > 0);

    return named;
}

fn file_holds_a_test(context: *const Context) bool {
    for (test_attributes) |marker| {
        if (scan.find(&.{ .haystack = context.source, .needle = marker }) != null) return true;
    }

    for (Context.callable_categories) |category| {
        for (context.front.nodes_of(category)) |position| {
            const function = context.view(position);

            assert(function.category() == category);

            if (tests_by_name(context, function)) return true;
            if (runs_as_a_test_callback(context, function)) return true;
        }
    }

    return false;
}

fn names_a_test_path(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    if (path_holds_a_segment(path, &test_directories)) return true;

    const file = scylla.path.file_name(path);

    assert(file.len <= path.len);
    assert(std.mem.findScalar(u8, file, '/') == null);

    for (test_file_suffixes) |suffix| {
        if (std.mem.endsWith(u8, file, suffix)) return true;
    }

    if (scan.word_in(&test_module_names, file)) return true;

    if (std.mem.startsWith(u8, file, test_module_prefix)) {
        if (std.mem.endsWith(u8, file, test_module_extension)) return true;
    }

    for (test_file_markers) |marker| {
        if (scan.find(&.{ .haystack = file, .needle = marker }) != null) return true;
    }

    return false;
}

fn names_a_test_support_path(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    const named = path_holds_a_segment(path, &test_support_directories);

    if (named) assert(path.len > 0);

    return named;
}

pub fn path_holds_a_segment(path: []const u8, comptime directories: []const []const u8) bool {
    comptime assert(directories.len > 0);
    assert(path.len <= std.math.maxInt(u32));

    var segments = scylla.path.segments(path);

    for (0..path.len + 1) |_| {
        const segment = segments.next() orelse return false;

        assert(segment.len > 0);

        if (scan.word_in(directories, segment)) return true;
    }

    return false;
}

fn inside_a_test_body(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (inside_a_test_function(context, offset)) return true;

    const language = context.front.language;

    switch (language) {
        .odin, .rust => {},
        else => return false,
    }

    const token = context.lexer_index_from(offset);
    if (token >= context.tokens.len) return false;

    var frames = if (language == .odin)
        Frame.covering_in(context, .function, token)
    else
        Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;

        assert(covering.frame.covers(token));

        if (attributes_mark(context, covering.frame, &test_attributes)) return true;
    }

    return false;
}

fn inside_a_test_function(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    const innermost = context.function_at(offset) orelse return false;
    if (runs_as_a_test(context, innermost)) return true;

    var ancestors = innermost.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return false;

        switch (held.category()) {
            .function, .lambda => if (runs_as_a_test(context, held)) return true,
            else => {},
        }
    }

    return false;
}

fn runs_as_a_test(context: *const Context, function: View) bool {
    assert(function.as_function() != null);

    if (tests_by_name(context, function)) return true;
    return runs_as_a_test_callback(context, function);
}

fn attributes_mark(context: *const Context, frame: Frame, markers: []const []const u8) bool {
    assert(frame.header < context.tokens.len);
    assert(markers.len > 0);

    var line = context.line_of(context.tokens[frame.header].offset);

    for (0..Frame.attribute_count_max) |_| {
        if (line == 0) return false;

        line -= 1;

        const text = scan.trim_ascii(context.line_text(line));

        if (!std.mem.startsWith(u8, text, "#[")) {
            if (!std.mem.startsWith(u8, text, "@")) return false;
        }

        for (markers) |marker| {
            if (scan.find(&.{ .haystack = text, .needle = marker }) != null) return true;
        }
    }

    return false;
}

fn tests_by_name(context: *const Context, function: View) bool {
    assert(function.as_function() != null);
    assert(function.index() < context.front.node_count());

    if (function == .zig) {
        if (function.zig.kind() == .test_decl) return true;
    }

    const name = function.name_token() orelse return false;
    const text = context.front_text(name);

    if (!holds_a_test_prefix(text)) return false;
    if (names_a_test_path(project_path_of(context))) return true;
    if (!std.mem.startsWith(u8, text, test_word)) return false;
    return is_a_test_case_method(context, function);
}

fn holds_a_test_prefix(name: []const u8) bool {
    assert(name.len > 0);

    for (test_function_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }

    return false;
}

fn is_a_test_case_method(context: *const Context, function: View) bool {
    assert(function.as_function() != null);

    if (context.front.language != .python) return false;

    var ancestors = function.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return false;

        switch (held.category()) {
            .function, .lambda => return false,
            .@"struct" => return derives_a_test_case(context, held),
            else => {},
        }
    }

    return false;
}

fn derives_a_test_case(context: *const Context, class: View) bool {
    assert(class.span().end() <= context.source.len);

    const container = class.as_container() orelse return false;
    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse return false;
        const text = scan.trim_ascii(base.text(context.source));
        const dot = std.mem.findScalarLast(u8, text, '.');
        const name = if (dot) |index| text[index + 1 ..] else text;

        assert(name.len <= text.len);

        if (std.mem.endsWith(u8, name, test_case_suffix)) return true;
    }

    return false;
}

fn runs_as_a_test_callback(context: *const Context, function: View) bool {
    assert(function.as_function() != null);

    const arguments = function.parent() orelse return false;
    if (arguments.category() != .expression) return false;

    const call = arguments.parent() orelse return false;

    assert(call.index() < arguments.index());

    if (call.category() != .call) return false;

    const callee = call.child_first() orelse return false;
    const head = identifier_head(context.span_text(callee.span()));

    return scan.word_in(&test_calls, head);
}

fn identifier_head(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    for (text, 0..) |byte, index| {
        if (scan.is_identifier_part(byte)) continue;

        assert(index < text.len);

        return text[0..index];
    }

    return text;
}

fn expect_alike(
    comptime module: type,
    language: scylla.Language,
    sources: *const struct { control: []const u8, named: []const u8 },
) !void {
    assert(language.lexes());
    assert(sources.control.len > 0);
    assert(sources.named.len > 0);

    var control = try testing.analyze(module, language, sources.control);
    defer control.deinit();

    var named = try testing.analyze(module, language, sources.named);
    defer named.deinit();

    try std.testing.expect(control.count() > 0);
    try std.testing.expectEqual(control.count(), named.count());
}

fn findings_at(
    comptime module: type,
    options: *const struct { project_path: []const u8, source: []const u8 },
) !u32 {
    assert(options.source.len > 0);
    assert(options.project_path.len <= std.math.maxInt(u32));

    var settings = testing.settings;
    settings.project_path = options.project_path;

    var findings = try testing.analyze_settled(module, .python, options.source, &settings);
    defer findings.deinit();

    return findings.count();
}

test "a function named like a test outside a test file is production code" {
    const testimonial = "def testimonial_list(request):\n    names = [request]\n    return names\n";
    const benchmark = "def benchmark_report(request):\n    names = [request]\n    return names\n";
    const report = "def report_list(request):\n    names = [request]\n    return names\n";
    const queue = "import queue\n\n\ndef benchmark_queue():\n    return queue.Queue()\n";
    const queue_control = "import queue\n\n\ndef report_queue():\n    return queue.Queue()\n";
    const buffer = "pub fn testimonial_buffer(gpa: Allocator) ![]u8 {\n" ++
        "    return gpa.alloc(u8, 16);\n}\n";

    const buffer_control = "pub fn report_buffer(gpa: Allocator) ![]u8 {\n" ++
        "    return gpa.alloc(u8, 16);\n}\n";

    try expect_alike(no_dynamic_alloc, .python, &.{ .control = report, .named = testimonial });
    try expect_alike(no_dynamic_alloc, .python, &.{ .control = report, .named = benchmark });
    try expect_alike(no_dynamic_alloc, .zig, &.{ .control = buffer_control, .named = buffer });
    try expect_alike(bounded_queues, .python, &.{ .control = queue_control, .named = queue });
}

test "a test method of a test case class is test code wherever it sits" {
    const derived = "import unittest\n\n\nclass ViewTests(unittest.TestCase):\n" ++
        "    def test_list(self):\n        names = [1]\n        return names\n";

    const django = "class ViewTests(TestCase):\n    def test_list(self):\n" ++
        "        names = [1]\n        return names\n";

    const plain = "class Report:\n    def test_totals(self):\n        names = [1]\n" ++
        "        return names\n";

    const control = "class Report:\n    def totals(self):\n        names = [1]\n" ++
        "        return names\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, derived);
    try testing.expect_quiet(no_dynamic_alloc, .python, django);
    try expect_alike(no_dynamic_alloc, .python, &.{ .control = control, .named = plain });
}

test "a test path is read below the project root" {
    const source = "def collect(count):\n    names = [count]\n    return names\n";
    const control = try findings_at(no_dynamic_alloc, &.{ .project_path = "", .source = source });

    try std.testing.expect(control > 0);

    try std.testing.expectEqual(
        control,
        try findings_at(no_dynamic_alloc, &.{ .project_path = "app/views.py", .source = source }),
    );

    try std.testing.expectEqual(
        0,
        try findings_at(no_dynamic_alloc, &.{
            .project_path = "tests/helpers.py",
            .source = source,
        }),
    );

    try std.testing.expectEqual(
        0,
        try findings_at(no_dynamic_alloc, &.{
            .project_path = "orders/tests.py",
            .source = source,
        }),
    );

    const exempt_paths = [_][]const u8{
        "bench/runner.py",
        "benches/runner.py",
        "benchmarks/runner.py",
        "spec/runner.py",
        "test/runner.py",
        "testing/helpers.py",
        "__tests__/runner.py",
        "pkg/conftest.py",
    };

    for (exempt_paths) |path| {
        try std.testing.expectEqual(
            0,
            try findings_at(no_dynamic_alloc, &.{ .project_path = path, .source = source }),
        );
    }
}

test "a javascript arrow parameter named test does not mark a fixture as a test" {
    const arrow_test = "function outer(items) {\n    function inner() {}\n" ++
        "    return items.map(test => test.name);\n}\n";

    const real_test = "function testOuter(items) {\n" ++
        "    return items.map(item => item.name);\n}\n";

    var settings = testing.settings;
    settings.project_path = "test/ts014_fixture_arrow.js";

    var fixture_context: testing.Fixture = undefined;
    try fixture_context.init(.javascript, arrow_test);
    defer fixture_context.deinit();

    fixture_context.context.settings = &settings;

    try std.testing.expect(file_is_a_fixture(&fixture_context.context));

    var test_context: testing.Fixture = undefined;
    try test_context.init(.javascript, real_test);
    defer test_context.deinit();

    test_context.context.settings = &settings;

    try std.testing.expect(!file_is_a_fixture(&test_context.context));
}

test "a javascript arrow parameter named test is not test scope for allocation checks" {
    const named = "export function work(items: number[]): number[] {\n" ++
        "    const out: number[] = [];\n" ++
        "    items.forEach(test => { out.push(test); });\n    return out;\n}\n";

    const control = "export function work(items: number[]): number[] {\n" ++
        "    const out: number[] = [];\n" ++
        "    items.forEach(t => { out.push(t); });\n    return out;\n}\n";

    try expect_alike(no_dynamic_alloc, .typescript, &.{ .control = control, .named = named });
}
