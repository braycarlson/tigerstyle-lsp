const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Hygiene = scylla.testing.Hygiene;
const Source = Hygiene.Source;

const Found = struct {
    count: u32 = 0,
    lines: [found_count_max]u32 = undefined,

    fn add(found: *Found, line: u32) void {
        assert(line > 0);

        if (found.count < found_count_max) found.lines[found.count] = line;

        found.count += 1;
    }

    fn slice(found: *const Found) []const u32 {
        const stored = @min(found.count, found_count_max);

        assert(stored <= found.lines.len);

        return found.lines[0..stored];
    }
};

const OperatorPair = struct {
    child: std.zig.Ast.Node.Tag,
    parent: std.zig.Ast.Node.Tag,
};

const Report = struct {
    path: []const u8,
    problem: []const u8,
};

const options: Hygiene.Options = .{
    .banned = &.{
        "std.debug." ++ "assert(",
        "Self = " ++ "@This()",
        "== " ++ "error.",
        "!= " ++ "error.",
        "using" ++ "namespace",
        "@" ++ "Type(",
        "@" ++ "cImport",
        "@" ++ "intFromEnum",
        "@" ++ "enumFromInt",
        "std.fmt." ++ "bufPrint",
        "std.fmt." ++ "allocPrint",
        "std.mem." ++ "indexOf",
        "std.mem." ++ "lastIndexOf",
        "std." ++ "builtin.",
        "builtin." ++ "os.",
        "builtin." ++ "cpu.",
        "builtin." ++ "abi",
        "builtin." ++ "object_format",
        "builtin." ++ "mode",
        "std.fs." ++ "path",
        "std.heap." ++ "DebugAllocator",
        "std.meta." ++ "fieldNames",
        "std.meta." ++ "fieldInfo",
        "std.meta." ++ "fieldTypes",
    },
    .comments_allowed = false,
    .directory_roots_checked = true,
    .entry_points = &.{
        "examples/lint.zig",
        "src/harness/corpus_test.zig",
        "src/fuzz_tests.zig",
        "src/harness/golden_findings_test.zig",
        "src/harness/golden_tokens_test.zig",
        "src/harness/latency_test.zig",
        "src/main.zig",
        "src/harness/matrix_test.zig",
        "src/harness/precision_test.zig",
        "src/unit_tests.zig",
        "src/harness/watch_test.zig",
    },
    .layers = &.{
        .{ .imports = &.{}, .name = "testing" },
        .{ .imports = &.{"testing"}, .name = "linter" },
        .{ .imports = &.{ "linter", "testing" }, .name = "rules" },
        .{ .imports = &.{ "linter", "rules", "testing" }, .name = "config" },
        .{ .imports = &.{ "config", "linter", "rules", "testing" }, .name = "cli" },
        .{ .imports = &.{ "cli", "config", "linter", "rules", "testing" }, .name = "lsp" },
    },
    .root_imports_checked = true,
    .test_roots = &.{
        "src/harness/corpus_test.zig",
        "src/harness/golden_findings_test.zig",
        "src/harness/golden_tokens_test.zig",
        "src/harness/latency_test.zig",
        "src/harness/matrix_test.zig",
        "src/harness/precision_test.zig",
        "src/unit_tests.zig",
        "src/harness/watch_test.zig",
    },
};

const found_count_max = 1_024;
const source_bytes_max = Hygiene.source_bytes_max;

test "tidy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var sources = try Hygiene.sources_read(gpa, io, options.source_directories);
    defer Hygiene.sources_free(gpa, &sources);

    var problems: u32 = 0;

    for (sources.items) |*source| {
        problems += try Hygiene.file_check(gpa, source, &options);
        problems += try tree_check(gpa, source.*);
    }

    problems += try Hygiene.graph_check(gpa, sources.items, &options);
    problems += try Hygiene.layering_check(gpa, sources.items, &options);

    if (options.directory_roots_checked) {
        problems += try Hygiene.directory_roots_check(gpa, io, &options);
    }

    if (options.root_imports_checked) {
        problems += try Hygiene.root_imports_check(gpa, sources.items, &options);
    }

    try std.testing.expectEqual(0, problems);
}

test "a cleanup is followed by a blank line" {
    const source =
        \\fn spaced() void {
        \\    const first = acquire();
        \\    defer release(first);
        \\
        \\    use(first);
        \\}
        \\
        \\fn crowded() !void {
        \\    const first = acquire();
        \\    defer release(first);
        \\    const second = try acquire();
        \\    errdefer release(second);
        \\    use(second);
        \\}
        \\
        \\fn grouped() void {
        \\    defer if (ready()) {
        \\        release(0);
        \\    } else {
        \\        release(1);
        \\    };
        \\    errdefer release(2);
        \\    defer {
        \\        release(3);
        \\    }
        \\}
    ;

    const found = try found_in(source, cleanup_lines);

    try std.testing.expectEqualSlices(u32, &.{ 10, 12 }, found.slice());
}

test "bitwise and arithmetic operators do not mix without parentheses" {
    const source =
        \\const confusing = 1 + value << 3;
        \\const grouped = 1 + (value << 3);
        \\const masked = (value & 0xff) - 1;
        \\const shifted = value >> 2 * 3;
        \\const plain = value * 2 + 1;
    ;

    const found = try found_in(source, precedence_lines);

    try std.testing.expectEqualSlices(u32, &.{ 1, 4 }, found.slice());
}

test "a type function name ends in Type" {
    const source =
        \\fn ListType(comptime T: type) type {
        \\    return []T;
        \\}
        \\
        \\fn List(comptime T: type) type {
        \\    return []T;
        \\}
        \\
        \\fn list_of(comptime T: type) type {
        \\    return []T;
        \\}
        \\
        \\fn length(items: []const u8) u32 {
        \\    return @intCast(items.len);
        \\}
        \\
        \\const Callback = *const fn (u32) void;
    ;

    const found = try found_in(source, type_name_lines);

    try std.testing.expectEqualSlices(u32, &.{ 5, 9 }, found.slice());
}

fn tree_check(gpa: std.mem.Allocator, source: Source) !u32 {
    assert(source.path.len > 0);

    var ast = try std.zig.Ast.parse(gpa, source.text, .{ .mode = .zig, .recover = true });
    defer ast.deinit(gpa);

    var cleanup: Found = .{};
    var precedence: Found = .{};
    var type_names: Found = .{};

    cleanup_lines(&ast, &cleanup);
    precedence_lines(&ast, &precedence);
    type_name_lines(&ast, &type_names);

    const cleanup_report: Report = .{
        .path = source.path,
        .problem = "the cleanup is not followed by a blank line",
    };

    const precedence_report: Report = .{
        .path = source.path,
        .problem = "the operators mix bitwise and arithmetic",
    };

    const type_name_report: Report = .{
        .path = source.path,
        .problem = "the type function does not end in Type",
    };

    var problems: u32 = 0;

    problems += found_report(&cleanup_report, &cleanup);
    problems += found_report(&precedence_report, &precedence);
    problems += found_report(&type_name_report, &type_names);

    assert(problems <= ast.tokens.len + 3 * ast.nodes.len);

    return problems;
}

fn found_report(report: *const Report, found: *const Found) u32 {
    assert(report.path.len > 0);
    assert(report.problem.len > 0);

    for (found.slice()) |line| {
        std.debug.print("{s}:{d}: {s}\n", .{ report.path, line, report.problem });
    }

    return found.count;
}

fn cleanup_lines(ast: *const std.zig.Ast, found: *Found) void {
    const tags = ast.tokens.items(.tag);

    assert(tags.len > 0);
    assert(tags[tags.len - 1] == .eof);

    for (tags, 0..) |tag, index| {
        const cleanup = tag == .keyword_defer or tag == .keyword_errdefer;
        if (!cleanup) continue;

        const end = cleanup_end(tags, index) orelse continue;
        const next = end + 1;

        const closed = switch (tags[next]) {
            .eof, .keyword_defer, .keyword_errdefer, .r_brace => true,
            else => false,
        };

        if (closed) continue;

        const between = ast.source[ast.tokenStart(@intCast(end))..ast.tokenStart(@intCast(next))];
        if (std.mem.count(u8, between, "\n") > 1) continue;

        found.add(@intCast(ast.tokenLocation(0, @intCast(end)).line + 1));
    }
}

fn cleanup_end(tags: []const std.zig.Token.Tag, cleanup: usize) ?usize {
    assert(cleanup + 1 < tags.len);
    assert(tags[tags.len - 1] == .eof);

    var depth: u32 = 0;

    for (tags[cleanup + 1 ..], cleanup + 1..) |tag, index| {
        switch (tag) {
            .l_brace, .l_bracket, .l_paren => depth += 1,
            .r_brace, .r_bracket, .r_paren => {
                if (depth == 0) return null;

                depth -= 1;
            },
            .eof => return null,
            else => {},
        }

        if (depth > 0) continue;

        switch (tag) {
            .semicolon => return index,
            .r_brace => switch (tags[index + 1]) {
                .keyword_else => continue,
                .semicolon => {
                    assert(index + 1 < tags.len);

                    return index + 1;
                },
                else => return index,
            },
            else => {},
        }
    }

    unreachable;
}

fn precedence_lines(ast: *const std.zig.Ast, found: *Found) void {
    assert(ast.nodes.len > 0);

    for (0..ast.nodes.len) |index| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(index));
        const tag = ast.nodeTag(node);
        const operator = is_bitwise(tag) or is_arithmetic(tag);
        if (!operator) continue;

        const left, const right = ast.nodeData(node).node_and_node;

        for ([_]std.zig.Ast.Node.Index{ left, right }) |child| {
            if (!operators_mix(.{ .child = ast.nodeTag(child), .parent = tag })) continue;

            found.add(@intCast(ast.tokenLocation(0, ast.firstToken(node)).line + 1));
        }
    }
}

fn operators_mix(pair: OperatorPair) bool {
    if (pair.parent == .root) return false;
    if (pair.child == .root) return false;
    if (is_bitwise(pair.parent)) return is_arithmetic(pair.child);
    if (is_arithmetic(pair.parent)) return is_bitwise(pair.child);
    return false;
}

fn is_bitwise(tag: std.zig.Ast.Node.Tag) bool {
    if (tag == .root) return false;

    return switch (tag) {
        .bit_and, .bit_or, .bit_xor, .shl, .shl_sat, .shr => true,
        else => false,
    };
}

fn is_arithmetic(tag: std.zig.Ast.Node.Tag) bool {
    if (tag == .root) return false;

    return switch (tag) {
        .add, .add_sat, .add_wrap, .div, .mod => true,
        .mul, .mul_sat, .mul_wrap, .sub, .sub_sat, .sub_wrap => true,
        else => false,
    };
}

fn type_name_lines(ast: *const std.zig.Ast, found: *Found) void {
    assert(ast.nodes.len > 0);

    for (0..ast.nodes.len) |index| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(index));
        if (ast.nodeTag(node) != .fn_decl) continue;

        var buffer: [1]std.zig.Ast.Node.Index = undefined;

        const prototype = ast.fullFnProto(&buffer, ast.nodeData(node).node_and_node[0]) orelse {
            continue;
        };

        const name_token = prototype.name_token orelse continue;
        const name = ast.tokenSlice(name_token);
        const typed = Hygiene.returns_a_type(ast, node) or std.ascii.isUpper(name[0]);
        if (!typed) continue;
        if (type_named(name)) continue;

        found.add(@intCast(ast.tokenLocation(0, name_token).line + 1));
    }
}

fn type_named(name: []const u8) bool {
    assert(name.len > 0);

    if (!std.ascii.isUpper(name[0])) return false;
    return std.mem.endsWith(u8, name, "Type");
}

fn found_in(source: [:0]const u8, comptime find: fn (*const std.zig.Ast, *Found) void) !Found {
    assert(source.len <= source_bytes_max);

    const gpa = std.testing.allocator;
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig, .recover = true });
    defer ast.deinit(gpa);

    var found: Found = .{};

    assert(ast.errors.len == 0);

    find(&ast, &found);

    return found;
}
