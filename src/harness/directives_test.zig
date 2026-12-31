const std = @import("std");
const assert = std.debug.assert;
const cli = @import("cli.zig");
const scylla = @import("scylla");
const Texts = std.ArrayList([]const u8);
const Workspace = @import("workspace.zig");
const Fixing = enum { none, safe, unsafe };

const Sandbox = struct {
    path: []u8,
    temporary: std.testing.TmpDir,

    fn of(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !Sandbox {
        assert(name.len > 0);

        var temporary = std.testing.tmpDir(.{ .iterate = false });
        errdefer temporary.cleanup();

        const source = try fixture(gpa, io, name);
        defer gpa.free(source);

        const body = try std.Io.Dir.cwd().readFileAlloc(io, source, gpa, .limited(body_bytes_max));
        defer gpa.free(body);

        const file_name = try gpa.print("{s}.rs", .{name});
        defer gpa.free(file_name);

        try temporary.dir.writeFile(io, .{ .sub_path = file_name, .data = body });

        const path = try std.Io.Dir.path.join(gpa, &.{
            std.testing.TmpDir.parent_dir_path,
            &temporary.sub_path,
            file_name,
        });

        assert(std.mem.endsWith(u8, path, ".rs"));

        return .{ .path = path, .temporary = temporary };
    }

    fn deinit(sandbox: *Sandbox, gpa: std.mem.Allocator) void {
        assert(sandbox.path.len > 0);

        gpa.free(sandbox.path);
        sandbox.temporary.cleanup();
        sandbox.* = undefined;
    }

    fn read(sandbox: *const Sandbox, gpa: std.mem.Allocator, io: std.Io) ![]u8 {
        assert(sandbox.path.len > 0);

        return std.Io.Dir.cwd().readFileAlloc(io, sandbox.path, gpa, .limited(body_bytes_max));
    }
};

const selected = "TS050,TS001,TS002,TS029,TS037,TS042,TS049";
const unknown_code = "TS050 the directive names a code tigerstyle-lsp does not carry";
const suppresses_nothing = "TS050 the directive suppresses nothing";
const dead_code_named = "TS050 TS002 suppresses nothing here";
const helper_fixed = "fn helper() {\n    let value = 1;\n}\n";
const body_bytes_max = 1 << 20;

fn fixture(gpa: std.mem.Allocator, io: std.Io, name: []const u8) ![]u8 {
    assert(name.len > 0);

    const path = try gpa.print("tests/fixtures/directives/{s}.rs", .{name});
    defer gpa.free(path);

    return cli.rooted(gpa, io, path);
}

fn printed(gpa: std.mem.Allocator, io: std.Io, path: []const u8, fixing: Fixing) ![]u8 {
    assert(path.len > 0);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--no-cache",
        "--exit-zero",
        "--format",
        "concise",
        "--preview",
        "--extend-select",
        selected,
    });

    if (fixing != .none) try command.argument(gpa, "--fix");
    if (fixing == .unsafe) try command.argument(gpa, "--unsafe-fixes");

    try command.argument(gpa, path);

    var output = try command.output(gpa, io);
    defer gpa.free(output.stderr);
    errdefer gpa.free(output.stdout);

    if (!output.success()) std.debug.print("{s} exits non-zero: {s}\n", .{ path, output.stderr });

    try std.testing.expect(output.success());

    return output.stdout;
}

fn reported(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !Texts {
    assert(name.len > 0);

    const path = try fixture(gpa, io, name);
    defer gpa.free(path);

    const text = try printed(gpa, io, path, .none);
    defer gpa.free(text);

    var found: Texts = .empty;
    errdefer cli.lines_free(gpa, &found);

    var lines: cli.Lines = .init(text);

    for (0..text.len + 1) |_| {
        const line = lines.next() orelse break;
        if (std.mem.find(u8, line, "TS050") == null) continue;

        _, const rest = std.mem.cut(u8, line, ": ") orelse return error.TestUnexpectedResult;

        _, const message = std.mem.cutScalar(u8, rest, ' ') orelse {
            return error.TestUnexpectedResult;
        };

        try found.append(gpa, try std.mem.replaceOwned(u8, gpa, message, " [*]", ""));
    }

    return found;
}

fn fixed(gpa: std.mem.Allocator, io: std.Io, name: []const u8, fixing: Fixing) ![]u8 {
    assert(name.len > 0);
    assert(fixing != .none);

    var sandbox: Sandbox = try .of(gpa, io, name);
    defer sandbox.deinit(gpa);

    gpa.free(try printed(gpa, io, sandbox.path, fixing));

    return sandbox.read(gpa, io);
}

fn windows_endings(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    assert(body.len > 0);

    var rendered: std.ArrayList(u8) = try .initCapacity(gpa, body.len * 2);
    errdefer rendered.deinit(gpa);

    for (body) |byte| {
        if (byte == '\n') rendered.appendAssumeCapacity('\r');

        rendered.appendAssumeCapacity(byte);
    }

    assert(rendered.items.len >= body.len);
    assert(rendered.items.len <= body.len * 2);

    return rendered.toOwnedSlice(gpa);
}

fn fixed_under_crlf(gpa: std.mem.Allocator, io: std.Io, name: []const u8) ![]u8 {
    assert(name.len > 0);

    var sandbox: Sandbox = try .of(gpa, io, name);
    defer sandbox.deinit(gpa);

    const body = try sandbox.read(gpa, io);
    defer gpa.free(body);

    const rendered = try windows_endings(gpa, body);
    defer gpa.free(rendered);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sandbox.path, .data = rendered });

    gpa.free(try printed(gpa, io, sandbox.path, .unsafe));

    return sandbox.read(gpa, io);
}

fn expect_reported(name: []const u8, expected: []const []const u8) !void {
    assert(name.len > 0);

    const gpa = std.testing.allocator;
    var found = try reported(gpa, std.testing.io, name);
    defer cli.lines_free(gpa, &found);

    try std.testing.expectEqual(expected.len, found.items.len);

    for (expected, found.items) |wanted, line| try std.testing.expectEqualStrings(wanted, line);
}

fn expect_fixed(options: *const struct { expected: []const u8, name: []const u8 }) !void {
    assert(options.name.len > 0);

    const gpa = std.testing.allocator;
    const text = try fixed(gpa, std.testing.io, options.name, .safe);
    defer gpa.free(text);

    try std.testing.expectEqualStrings(options.expected, text);
}

fn expect_fixed_when_unsafe(name: []const u8) !void {
    assert(name.len > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const path = try fixture(gpa, io, name);
    defer gpa.free(path);

    const original = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(body_bytes_max));
    defer gpa.free(original);

    const kept = try fixed(gpa, io, name, .safe);
    defer gpa.free(kept);

    const removed = try fixed(gpa, io, name, .unsafe);
    defer gpa.free(removed);

    try std.testing.expectEqualStrings(original, kept);
    try std.testing.expectEqualStrings(helper_fixed, removed);
}

test "an unknown code names itself" {
    try expect_reported("unknown", &.{unknown_code});
}

test "an unknown code is removed whole" {
    try expect_fixed(&.{ .expected = helper_fixed, .name = "unknown" });
}

test "an orphan enable names the region it closes" {
    try expect_reported("orphan", &.{"TS050 the directive closes no region"});
}

test "an orphan enable is removed whole" {
    try expect_fixed(&.{ .expected = helper_fixed, .name = "orphan" });
}

test "a wildcard that suppresses nothing says so" {
    try expect_reported("wildcard", &.{suppresses_nothing});
}

test "a wildcard that suppresses nothing is removed whole" {
    try expect_fixed_when_unsafe("wildcard");
}

test "a wildcard that suppresses nothing is removed whole under crlf" {
    const gpa = std.testing.allocator;
    const text = try fixed_under_crlf(gpa, std.testing.io, "wildcard");
    defer gpa.free(text);

    try std.testing.expectEqualStrings("fn helper() {\r\n    let value = 1;\r\n}\r\n", text);
}

test "a partly dead directive says so" {
    try expect_reported("partial", &.{dead_code_named});
}

test "a partly dead directive keeps the codes that still fire" {
    try expect_fixed(&.{
        .expected = "fn helper() {\n   // tigerstyle-ignore: TS029\n   let value = 1;\n}\n",
        .name = "partial",
    });
}

test "a trailing directive is removed without its line" {
    try expect_reported("trailing", &.{unknown_code});
    try expect_fixed(&.{ .expected = helper_fixed, .name = "trailing" });
}

test "a file directive that suppresses something reports nothing" {
    try expect_reported("file", &.{});

    try expect_fixed(&.{
        .expected = "// tigerstyle-file-ignore: TS029\nfn helper() {\n   let value = 1;\n}\n",
        .name = "file",
    });
}

test "a region closed before the finding leaves the disable unused" {
    try expect_reported("reopened", &.{suppresses_nothing});
}

test "a closed region takes both directives when the fix converges" {
    try expect_fixed(&.{ .expected = "fn helper() {\n   let value = 1;\n}\n", .name = "reopened" });
}

test "a malformed code of any shape is unknown" {
    try expect_reported("malformed", &.{ unknown_code, unknown_code, unknown_code, unknown_code });
    try expect_fixed(&.{ .expected = helper_fixed, .name = "malformed" });
}

test "a prose first word after a directive reads as a wildcard" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .name = "prose-wildcard",
        .suite = "directives",
    });

    defer workspace.deinit();

    const suppressed =
        \\def recurse(n):
        \\    # tigerstyle-ignore: because the depth is bounded
        \\    return recurse(n - 1)
        \\
    ;

    const lowercase =
        \\# tigerstyle-ignore: ts015
        \\f = lambda x: x
        \\
    ;

    const unused_prose =
        \\// tigerstyle-ignore: because nothing fires here
        \\fn helper() {
        \\    let value = 1;
        \\}
        \\
    ;

    const suppressed_path = try workspace.write(&.{ .body = suppressed, .name = "suppressed.py" });
    const lowercase_path = try workspace.write(&.{ .body = lowercase, .name = "lowercase.py" });
    const suppressed_out = try printed(gpa, io, suppressed_path, .none);
    defer gpa.free(suppressed_out);

    try std.testing.expect(std.mem.find(u8, suppressed_out, "TS001") == null);
    try std.testing.expect(std.mem.find(u8, suppressed_out, "TS050") == null);

    const lowercase_out = try printed(gpa, io, lowercase_path, .none);
    defer gpa.free(lowercase_out);

    try std.testing.expect(std.mem.find(u8, lowercase_out, "TS015") == null);
    try std.testing.expect(std.mem.find(u8, lowercase_out, "TS050") == null);

    const unused_path = try workspace.write(&.{ .body = unused_prose, .name = "unused.rs" });
    const unused_out = try printed(gpa, io, unused_path, .none);
    defer gpa.free(unused_out);

    try std.testing.expect(std.mem.find(u8, unused_out, "TS050") != null);
    try std.testing.expect(std.mem.find(u8, unused_out, "suppresses nothing") != null);
    try std.testing.expect(std.mem.find(u8, unused_out, "does not carry") == null);
}

test "a directive that lists no code reads as a wildcard" {
    try expect_reported("bare", &.{suppresses_nothing});
    try expect_fixed_when_unsafe("bare");
}

test "a directive that keeps two codes writes them with a separator" {
    try expect_reported("kept", &.{dead_code_named});

    try expect_fixed(&.{
        .expected = "fn helper() {\n   // tigerstyle-ignore: TS029, TS037\n   let btn = 1;\n}\n",
        .name = "kept",
    });
}

test "a suppressed finding reaches no report path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try expect_reported("quiet", &.{});

    const path = try fixture(gpa, io, "quiet");
    defer gpa.free(path);

    const text = try printed(gpa, io, path, .none);
    defer gpa.free(text);

    try std.testing.expectEqualStrings("", std.mem.trim(u8, text, &std.ascii.whitespace));
}

test "a directive reaches the item its annotation heads" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const path = try fixture(gpa, io, "annotated");
    defer gpa.free(path);

    const text = try printed(gpa, io, path, .none);
    defer gpa.free(text);

    var named: Texts = .empty;
    defer named.deinit(gpa);

    var lines: cli.Lines = .init(text);

    for (0..text.len + 1) |_| {
        const line = lines.next() orelse break;

        if (std.mem.find(u8, line, "TS042") != null) try named.append(gpa, line);
    }

    if (named.items.len != 1) std.debug.print("{s}\n", .{text});

    try std.testing.expectEqual(1, named.items.len);
    try std.testing.expect(std.mem.find(u8, named.items[0], "HTTPState") != null);
    try expect_reported("annotated", &.{});
}

test "every report path carries a fixture" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const path = try cli.rooted(gpa, io, "tests/fixtures/directives");
    defer gpa.free(path);

    var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer directory.close(io);

    var named: Texts = .empty;
    defer cli.lines_free(gpa, &named);

    var entries = directory.iterate();

    for (0..body_bytes_max) |_| {
        const entry = try entries.next(io) orelse break;

        try named.append(gpa, try gpa.dupe(u8, entry.name));
    }

    std.mem.sort([]const u8, named.items, {}, cli.text_less);

    const expected = [_][]const u8{
        "annotated.rs",
        "bare.rs",
        "file.rs",
        "kept.rs",
        "malformed.rs",
        "orphan.rs",
        "partial.rs",
        "quiet.rs",
        "reopened.rs",
        "trailing.rs",
        "unknown.rs",
        "wildcard.rs",
    };

    try std.testing.expectEqual(expected.len, named.items.len);

    for (expected, named.items) |wanted, name| try std.testing.expectEqualStrings(wanted, name);
}

fn suppressed_run(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const struct {
        adding: bool,
        code: u8,
        path: []const u8,
        rules: []const u8,
    },
) !void {
    assert(options.path.len > 0);
    assert(options.rules.len > 0);
    assert(options.code <= 1);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--no-cache",
        "--preview",
        "--select",
        options.rules,
    });

    if (options.adding) try command.argument(gpa, "--add-suppressions");

    try command.argument(gpa, options.path);

    var output = try command.output(gpa, io);
    defer output.deinit(gpa);

    if (output.code != options.code) {
        std.debug.print("check failed: {s}\n{s}\n", .{ output.stdout, output.stderr });
    }

    try std.testing.expectEqual(@as(?u8, options.code), output.code);
    try std.testing.expect(std.mem.find(u8, output.stderr, "did not converge") == null);
}

fn suppressed_source(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const struct {
        body: []const u8,
        code: u8,
        name: []const u8,
        rules: []const u8,
    },
) ![]u8 {
    assert(options.name.len > 0);
    assert(options.rules.len > 0);
    assert(options.code <= 1);

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = options.name, .data = options.body });

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        options.name,
    });

    defer gpa.free(path);

    try suppressed_run(gpa, io, &.{
        .adding = true,
        .code = options.code,
        .path = path,
        .rules = options.rules,
    });

    try suppressed_run(gpa, io, &.{
        .adding = false,
        .code = options.code,
        .path = path,
        .rules = options.rules,
    });

    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(body_bytes_max));
}

test "add suppressions merges findings and extends directives on one line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const python = try suppressed_source(gpa, io, &.{
        .body = "def f(a, b):\n    return a + b\n",
        .code = 0,
        .name = "multi.py",
        .rules = "ALL",
    });

    defer gpa.free(python);

    const zig = try suppressed_source(gpa, io, &.{
        .body = "pub fn foo(a: u32, b: u32) u32 {\n    return a + b;\n}\n",
        .code = 0,
        .name = "multi.zig",
        .rules = "ALL",
    });

    defer gpa.free(zig);

    const reasoned = try suppressed_source(gpa, io, &.{
        .body = "def f(a, b):  # tigerstyle-ignore: TS004 -- keep\n    return a + b\n",
        .code = 0,
        .name = "reason.py",
        .rules = "ALL",
    });

    defer gpa.free(reasoned);

    const zig_line =
        "pub fn foo(a: u32, b: u32) u32 { " ++
        "// tigerstyle-ignore: TS022, TS033, TS037\n";

    try std.testing.expect(
        std.mem.find(u8, python, "def f(a, b):  # tigerstyle-ignore: TS037, TS022\n") != null,
    );
    try std.testing.expect(std.mem.find(u8, zig, zig_line) != null);
    try std.testing.expect(
        std.mem.find(u8, reasoned, "# tigerstyle-ignore: TS004, TS037, TS022 -- keep\n") != null,
    );
}

test "add suppressions keeps python strings, continuations, and crlf valid" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const long_line: [105]u8 = @splat('a');

    const dash = try suppressed_source(gpa, io, &.{
        .body = "def f(a):  # note -- keep\n    return a\n",
        .code = 0,
        .name = "dash.py",
        .rules = "ALL",
    });

    defer gpa.free(dash);

    const multiline = try suppressed_source(gpa, io, &.{
        .body = "value = \"\"\"hello\n" ++ long_line ++ "\nworld\"\"\"\n",
        .code = 0,
        .name = "multiline.py",
        .rules = "ALL",
    });

    defer gpa.free(multiline);

    const continued = try suppressed_source(gpa, io, &.{
        .body = "x = 1 + \\\n    2\n",
        .code = 0,
        .name = "continued.py",
        .rules = "ALL",
    });

    defer gpa.free(continued);

    const crlf = try suppressed_source(gpa, io, &.{
        .body = "def f(a, b):\r\n    return a + b\r\n",
        .code = 0,
        .name = "crlf.py",
        .rules = "ALL",
    });

    defer gpa.free(crlf);

    try std.testing.expect(std.mem.find(u8, dash, "# tigerstyle-ignore:") != null);
    try std.testing.expect(std.mem.find(u8, multiline, "# tigerstyle-disable: TS012\n") != null);
    try std.testing.expect(std.mem.find(u8, multiline, "\n" ++ long_line ++ "\n") != null);
    try std.testing.expect(std.mem.find(u8, continued, "\\  #") == null);
    try std.testing.expect(std.mem.find(u8, crlf, "\r ") == null);
}

test "add suppressions keeps zig doc comments and multiline strings valid" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const long_line: [105]u8 = @splat('a');

    const zig_doc = try suppressed_source(gpa, io, &.{
        .body = "/// " ++ long_line ++ "\npub fn f() void {}\n",
        .code = 0,
        .name = "doc.zig",
        .rules = "TS012",
    });

    defer gpa.free(zig_doc);

    const zig_multiline = try suppressed_source(gpa, io, &.{
        .body = "pub const text =\n    \\\\" ++ long_line ++ "\n;\n",
        .code = 0,
        .name = "ml.zig",
        .rules = "TS012",
    });

    defer gpa.free(zig_multiline);

    try std.testing.expect(std.mem.startsWith(u8, zig_doc, "// tigerstyle-ignore: TS012\n/// "));
    try std.testing.expect(std.mem.find(u8, zig_multiline, "\\\\" ++ long_line ++ "\n") != null);
}

test "add suppressions places file directives on docstring and shebang files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const docstring = try suppressed_source(gpa, io, &.{
        .body = "\"\"\"Module header.\n\nDetails.\n\"\"\"\n\n" ++
            "def helper(value):\n    return value\n",
        .code = 0,
        .name = "doc.py",
        .rules = "ALL",
    });

    defer gpa.free(docstring);

    const shebang = try suppressed_source(gpa, io, &.{
        .body = "#!/usr/bin/env python3\ndef helper(value):\n    return value\n",
        .code = 0,
        .name = "script.py",
        .rules = "ALL",
    });

    defer gpa.free(shebang);

    const expected = "#!/usr/bin/env python3\n# tigerstyle-file-ignore: TS004\n";

    try std.testing.expect(std.mem.startsWith(u8, docstring, "# tigerstyle-file-ignore: TS004\n"));
    try std.testing.expect(std.mem.startsWith(u8, shebang, expected));
}

test "add suppressions keeps a python coding line in the first two lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const body = "# Module header\n# -*- coding: latin-1 -*-\n# caf\xe9\ndef helper(value):\n" ++
        "    return value\n";

    const header = "# Module header\n# -*- coding: latin-1 -*-\n";

    const filed = try suppressed_source(gpa, io, &.{
        .body = body,
        .code = 0,
        .name = "filed.py",
        .rules = "TS004",
    });

    defer gpa.free(filed);

    const commented = try suppressed_source(gpa, io, &.{
        .body = body,
        .code = 1,
        .name = "commented.py",
        .rules = "TS004,TS031",
    });

    defer gpa.free(commented);

    const expected = header ++ "# tigerstyle-file-ignore: TS004\n# caf\xe9\n";

    try std.testing.expect(std.mem.startsWith(u8, filed, expected));
    try std.testing.expect(std.mem.startsWith(u8, commented, header));
    try std.testing.expect(std.mem.find(u8, commented, "# caf\xe9\n") != null);

    const declared = scylla.python.encoding.declaration(commented);

    try std.testing.expectEqualStrings("latin-1", declared.name.text(commented));
}

test "add suppressions wraps a docstring with findings on several lines and handles TS050" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const long_line: [105]u8 = @splat('a');

    const docstring = try suppressed_source(gpa, io, &.{
        .body = "def helper():\n    \"\"\"" ++ long_line ++ "\n    " ++ long_line ++
            "\n    \"\"\"\n    return 1\n",
        .code = 0,
        .name = "multi_doc.py",
        .rules = "ALL",
    });

    defer gpa.free(docstring);

    const unused = try suppressed_source(gpa, io, &.{
        .body = "# tigerstyle-ignore: TS999\nvalue = 1\n",
        .code = 0,
        .name = "unused_dir.py",
        .rules = "ALL",
    });

    defer gpa.free(unused);

    try std.testing.expect(std.mem.find(u8, docstring, "# tigerstyle-disable: TS012\n") != null);
    try std.testing.expect(std.mem.find(u8, docstring, "# tigerstyle-enable: TS012\n") != null);
    try std.testing.expect(std.mem.find(u8, docstring, "# tigerstyle-ignore: TS050") == null);
    try std.testing.expect(std.mem.find(u8, unused, "# tigerstyle-ignore: TS050\n") != null);
}

fn many_findings_source(gpa: std.mem.Allocator, count: u32) ![]u8 {
    assert(count > 0);
    assert(count <= 4_096);

    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(gpa);

    for (0..count) |index| {
        const line = try gpa.print("pub const camelCase{d}: u32 = {d};\n", .{ index, index });
        defer gpa.free(line);

        try buffer.appendSlice(gpa, line);
    }

    return buffer.toOwnedSlice(gpa);
}

fn suppress_limit_run(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) !cli.Output {
    assert(path.len > 0);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--no-cache",
        "--format",
        "concise",
        "--preview",
        "--select",
        "TS032",
        "--add-suppressions",
        path,
    });

    return command.output(gpa, io);
}

const LimitCase = struct {
    code: u8,
    count: u32,
    expected: ?[]const u8,
    name: []const u8,
    remaining: u32,
};

fn expect_suppress_limit(
    gpa: std.mem.Allocator,
    io: std.Io,
    temporary: *std.testing.TmpDir,
    case: *const LimitCase,
) !void {
    assert(case.count >= 1_024);
    assert(case.name.len > 0);

    const body = try many_findings_source(gpa, case.count);
    defer gpa.free(body);

    try temporary.dir.writeFile(io, .{ .sub_path = case.name, .data = body });

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        case.name,
    });

    defer gpa.free(path);

    var output = try suppress_limit_run(gpa, io, path);
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(?u8, case.code), output.code);
    try std.testing.expectEqual(
        case.remaining,
        @as(u32, @intCast(std.mem.count(u8, output.stdout, "TS032"))),
    );

    const written = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(body_bytes_max));
    defer gpa.free(written);

    const inserted: u32 = @intCast(std.mem.count(u8, written, "// tigerstyle-ignore: TS032"));

    try std.testing.expectEqual(@as(u32, 1_024), inserted);

    if (case.expected) |message| {
        const mentions: u32 = @intCast(std.mem.count(u8, output.stderr, message));

        try std.testing.expectEqual(@as(u32, 1), mentions);

        var repeat = try suppress_limit_run(gpa, io, path);
        defer repeat.deinit(gpa);

        const repeat_mentions: u32 = @intCast(std.mem.count(u8, repeat.stderr, message));

        try std.testing.expectEqual(@as(?u8, case.code), repeat.code);
        try std.testing.expectEqual(@as(u32, 1), repeat_mentions);
    } else {
        try std.testing.expect(std.mem.find(u8, output.stderr, "directive limit") == null);
    }
}

test "add suppressions warns when the directive limit is reached" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const cases = [_]LimitCase{
        .{
            .code = 1,
            .count = 1_050,
            .expected = "hit the 1024 directive limit; 26 findings remain unsuppressed",
            .name = "over_limit.zig",
            .remaining = 26,
        },
        .{
            .code = 1,
            .count = 1_025,
            .expected = "hit the 1024 directive limit; 1 finding remains unsuppressed",
            .name = "one_over_limit.zig",
            .remaining = 1,
        },
        .{
            .code = 0,
            .count = 1_024,
            .expected = null,
            .name = "at_limit.zig",
            .remaining = 0,
        },
    };

    for (&cases) |*case| {
        try expect_suppress_limit(gpa, io, &temporary, case);
    }
}

test "add suppressions wraps a multi-line comment run for TS031 without creeping" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const zig_run = try suppressed_source(gpa, io, &.{
        .body = "// first line.\n// second line\npub fn f() void {}\n",
        .code = 0,
        .name = "comment_run.zig",
        .rules = "TS031,TS050",
    });

    defer gpa.free(zig_run);

    const python_run = try suppressed_source(gpa, io, &.{
        .body = "# first line.\n# second line\ndef f():\n    return 1\n",
        .code = 0,
        .name = "comment_run.py",
        .rules = "TS031,TS050",
    });

    defer gpa.free(python_run);

    const expected_zig =
        "// tigerstyle-disable: TS031\n" ++
        "// first line.\n" ++
        "// second line\n" ++
        "// tigerstyle-enable: TS031\n" ++
        "pub fn f() void {}\n";

    const expected_python =
        "# tigerstyle-disable: TS031\n" ++
        "# first line.\n" ++
        "# second line\n" ++
        "# tigerstyle-enable: TS031\n" ++
        "def f():\n" ++
        "    return 1\n";

    try std.testing.expectEqualStrings(expected_zig, zig_run);
    try std.testing.expectEqualStrings(expected_python, python_run);
}

test "add suppressions skips line directives covered by a file ignore it writes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const result = try suppressed_source(gpa, io, &.{
        .body = "pub fn badName() void {}\n",
        .code = 0,
        .name = "FileAndInner.zig",
        .rules = "TS032,TS050",
    });

    defer gpa.free(result);

    try std.testing.expect(std.mem.startsWith(u8, result, "// tigerstyle-file-ignore: TS032\n"));
    try std.testing.expect(std.mem.find(u8, result, "tigerstyle-ignore:") == null);
}

test "add suppressions never places a directive inside a python f-string field" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const long_word: [95]u8 = @splat('a');

    const body = "def show(name):\n    return f\"{\n        " ++
        long_word ++
        "\n    }\"\n";

    const result = try suppressed_source(gpa, io, &.{
        .body = body,
        .code = 0,
        .name = "fstring.py",
        .rules = "TS012",
    });

    defer gpa.free(result);

    try std.testing.expect(std.mem.find(u8, result, "# tigerstyle-disable: TS012\n") != null);
    try std.testing.expect(std.mem.find(u8, result, "# tigerstyle-enable: TS012\n") != null);
    try std.testing.expect(std.mem.find(u8, result, long_word ++ "  #") == null);
}

test "directives for TS051 to TS063 are accepted by TS050" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const result = try suppressed_source(gpa, io, &.{
        .body = "values = [\n    1,\n    2\n]\n",
        .code = 0,
        .name = "preview_dir.py",
        .rules = "TS055,TS050",
    });

    defer gpa.free(result);

    try std.testing.expect(std.mem.find(u8, result, "# tigerstyle-ignore: TS055") != null);
}

test "uppercase and mixed-case directives suppress findings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const active =
        "# TIGERSTYLE-IGNORE: TS015\n" ++
        "f = lambda v: v\n" ++
        "# Tigerstyle-Ignore: TS015\n" ++
        "g = lambda v: v\n" ++
        "# TIGERSTYLE-DISABLE: TS015\n" ++
        "h = lambda v: v\n" ++
        "# TIGERSTYLE-ENABLE: TS015\n";

    const file_ignored = "# TIGERSTYLE-FILE-IGNORE: TS015\nf = lambda v: v\n";

    try temporary.dir.writeFile(io, .{ .sub_path = "active.py", .data = active });
    try temporary.dir.writeFile(io, .{ .sub_path = "file.py", .data = file_ignored });

    const active_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "active.py",
    });

    defer gpa.free(active_path);

    const file_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "file.py",
    });

    defer gpa.free(file_path);

    var clean = try cli.Command.init(gpa, io);
    defer clean.deinit(gpa);

    try clean.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--no-cache",
        "--select",
        "TS015,TS050",
        active_path,
        file_path,
    });

    var clean_out = try clean.output(gpa, io);
    defer clean_out.deinit(gpa);

    try std.testing.expectEqual(@as(?u8, 0), clean_out.code);
    try std.testing.expectEqualStrings("", clean_out.stdout);
}

test "unused uppercase directives report TS050 and fix cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{
        .sub_path = "unused.py",
        .data = "# TIGERSTYLE-IGNORE: TS015\nx = 1\n",
    });

    const unused_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "unused.py",
    });

    defer gpa.free(unused_path);

    var fix = try cli.Command.init(gpa, io);
    defer fix.deinit(gpa);

    try fix.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--no-cache",
        "--select",
        "TS015,TS050",
        "--fix",
        unused_path,
    });

    var fix_out = try fix.output(gpa, io);
    defer fix_out.deinit(gpa);

    try std.testing.expectEqual(@as(?u8, 0), fix_out.code);

    const rewritten = try std.Io.Dir.cwd().readFileAlloc(
        io,
        unused_path,
        gpa,
        .limited(body_bytes_max),
    );

    defer gpa.free(rewritten);

    try std.testing.expectEqualStrings("x = 1\n", rewritten);
}
